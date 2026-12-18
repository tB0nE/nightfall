// Loopback tracking bridge for the isolated Monado virtual device.
#include "pcvr_meteor_tracking.h"
#include "pcvr_meteor_haptics.h"
#ifdef _WIN32
#define NOMINMAX
#include <winsock2.h>
#include <ws2tcpip.h>
using socket_type = SOCKET;
using pollfd = WSAPOLLFD;
static constexpr socket_type invalid_socket = INVALID_SOCKET;
static int poll(pollfd *items, unsigned long count, int timeout) { return WSAPoll(items,count,timeout); }
static void close(socket_type socket) { closesocket(socket); }
#else
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <unistd.h>
using socket_type = int;
static constexpr socket_type invalid_socket = -1;
#endif
#include <atomic>
#include <thread>
#include <mutex>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cerrno>

namespace {
uint64_t now_ns() {
    return uint64_t(std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count());
}
struct Client {
    std::atomic<bool> stop{false}, failed{false}, ready{false};
    std::thread worker;
    std::mutex mutex;
    MeteorTrackingSample sample;
    MeteorHeadsetOptics optics;
    MeteorControllerSample controllers;
    uint64_t controller_ns=0;
    MeteorHandSample hands;
    uint64_t hand_ns=0;
    uint64_t mapped_ns=0;
    std::array<MeteorHaptic,2> haptics{};
    std::array<bool,2> haptic_pending{};
    socket_type fd=invalid_socket;
#ifdef _WIN32
    bool winsock_started=false;
#endif
    void disconnected() {
        failed.store(true);
        std::fprintf(stderr,"METEOR_TRACKING_DISCONNECTED reason=transport_or_protocol\n");
        std::fflush(stderr);
    }
    ~Client() {
        stop.store(true); if(worker.joinable()) worker.join(); if(fd!=invalid_socket) close(fd);
#ifdef _WIN32
        if(winsock_started) WSACleanup();
#endif
    }
    bool io(void *data,size_t length,bool writing,uint64_t deadline) {
        auto *p=static_cast<uint8_t *>(data);
        while(length && !stop.load() && now_ns()<deadline) {
            pollfd item{fd,short(writing ? POLLOUT : POLLIN),0};
            int n=poll(&item,1,10);
#ifdef _WIN32
            if(n<0 && WSAGetLastError()==WSAEINTR) continue;
#else
            if(n<0 && errno==EINTR) continue;
#endif
            if(n<0) return false;
            if(!n) continue;
#ifdef _WIN32
            auto count=writing ? send(fd,reinterpret_cast<const char *>(p),int(length),0) : recv(fd,reinterpret_cast<char *>(p),int(length),0);
            if(count<0 && (WSAGetLastError()==WSAEINTR || WSAGetLastError()==WSAEWOULDBLOCK)) continue;
#else
            auto count=writing ? send(fd,p,length,MSG_NOSIGNAL) : recv(fd,p,length,0);
            if(count<0 && (errno==EINTR || errno==EAGAIN)) continue;
#endif
            if(count<=0) return false;
            p+=count; length-=size_t(count);
        }
        return !length;
    }
    static std::array<uint8_t,32> request(const char *kind) {
        std::array<uint8_t,32> h{}; std::memcpy(h.data(),kind,4);
        meteor_xr_put(h.data()+4,1,2); meteor_xr_put(h.data()+6,32,2); return h;
    }
    void run() {
        const bool input_enabled=std::getenv("METEOR_XR_CONTROLLERS")!=nullptr;
        const bool full_input=std::getenv("METEOR_XR_TOUCH_INPUTS")!=nullptr;
        // Meteor sets this only when the headset said it can send hand joints;
        // an older headset's endpoint would drop the connection on NFXK.
        const bool hands_enabled=input_enabled && std::getenv("METEOR_XR_HAND_JOINTS")!=nullptr;
        MeteorClockMapping clock;
        for(int i=0;i<8;++i) {
            auto h=request("NFXC"); uint64_t h0=now_ns(); meteor_xr_put(h.data()+8,h0,8);
            uint64_t deadline=h0+2000000000;
            if(!io(h.data(),h.size(),true,deadline) || !io(h.data(),h.size(),false,deadline) ||
                std::memcmp(h.data(),"NFXC",4) || meteor_xr_le(h.data()+4,2)!=1 ||
                meteor_xr_le(h.data()+6,2)!=32 || meteor_xr_le(h.data()+8,8)!=h0 ||
                !clock.observe(h0,meteor_xr_le(h.data()+16,8),meteor_xr_le(h.data()+24,8),now_ns())) {
                failed.store(!stop.load()); return;
            }
        }
        std::fprintf(stderr,"METEOR_TRACKING_CLOCK uncertainty_ns=%llu\n",(unsigned long long)clock.uncertainty_ns());
        if(std::getenv("METEOR_XR_HEADSET_OPTICS")) {
            auto h=request("NFXO"); std::array<uint8_t,MeteorOpticsWire::size> packet{};
            uint64_t deadline=now_ns()+2000000000;
            if(!io(h.data(),h.size(),true,deadline) || !io(packet.data(),packet.size(),false,deadline) ||
                !MeteorOpticsWire::decode(packet,optics)) { failed.store(true); return; }
            std::fprintf(stderr,"METEOR_HEADSET_OPTICS epoch=%llu left_x=%.6f right_x=%.6f\n",
                (unsigned long long)optics.epoch,optics.eyes[0],optics.eyes[11]);
        }
        MeteorTrackingWire wire;
        MeteorControllerWire input_wire(full_input);
        MeteorHandWire hand_wire;
        uint32_t haptic_sequence=0;
        while(!stop.load()) {
            auto h=request("NFXP"); std::array<uint8_t,64> packet{};
            uint64_t deadline=now_ns()+2000000000;
            MeteorTrackingSample incoming; uint64_t mapped=0;
            if(!io(h.data(),h.size(),true,deadline) || !io(packet.data(),packet.size(),false,deadline) ||
                !wire.accept(packet,incoming) || !clock.to_host(incoming.client_ns,mapped) ||
                (optics.epoch && incoming.epoch!=optics.epoch)) break;
            uint64_t receipt=now_ns();
            if((mapped>receipt ? mapped-receipt : receipt-mapped)>250000000+clock.uncertainty_ns()) break;
            MeteorControllerSample input; uint64_t input_ns=0;
            if(input_enabled) {
                auto request_input=request(full_input ? "NFXJ" : "NFXI"); std::array<uint8_t,MeteorControllerWire::size> packet_input{};
                if(!io(request_input.data(),request_input.size(),true,deadline) || !io(packet_input.data(),packet_input.size(),false,deadline) ||
                    !input_wire.accept(packet_input,input) || input.epoch!=incoming.epoch || !clock.to_host(input.client_ns,input_ns)) break;
                uint64_t now=now_ns(); if((input_ns>now ? input_ns-now : now-input_ns)>250000000+clock.uncertainty_ns()) break;
            }
            MeteorHandSample hand_input; uint64_t hand_input_ns=0;
            if(hands_enabled) {
                auto request_hands=request("NFXK"); std::array<uint8_t,MeteorHandWire::size> packet_hands{};
                if(!io(request_hands.data(),request_hands.size(),true,deadline) || !io(packet_hands.data(),packet_hands.size(),false,deadline) ||
                    !hand_wire.accept(packet_hands,hand_input) || hand_input.epoch!=incoming.epoch || !clock.to_host(hand_input.client_ns,hand_input_ns)) break;
                uint64_t now=now_ns(); if((hand_input_ns>now ? hand_input_ns-now : now-hand_input_ns)>250000000+clock.uncertainty_ns()) break;
            }
            {
                std::lock_guard<std::mutex> lock(mutex);
                sample=incoming; mapped_ns=mapped;
                controllers=input; controller_ns=input_ns;
                hands=hand_input; hand_ns=hand_input_ns;
            }
            if(!ready.exchange(true)) std::fprintf(stderr,"METEOR_TRACKING_READY epoch=%llu; client tracking space adopted as virtual floor origin (updated Quest client: STAGE); latest-only/no prediction\n",(unsigned long long)incoming.epoch);
            for(unsigned hand=0;hand<2;++hand) {
                MeteorHaptic pulse; bool pending=false;
                { std::lock_guard<std::mutex> lock(mutex);
                    pending=haptic_pending[hand]; pulse=haptics[hand]; haptic_pending[hand]=false; }
                if(!pending || now_ns()-pulse.received_ns>150000000) continue;
                pulse.epoch=incoming.epoch; pulse.sequence=haptic_sequence++;
                auto command=MeteorHapticWire::encode(pulse),ack=command;
                uint64_t end=now_ns()+250000000;
                if(!io(command.data(),command.size(),true,end) || !io(ack.data(),ack.size(),false,end) || ack!=command) {
                    disconnected(); return;
                }
                std::fprintf(stderr,"METEOR_HAPTIC_SENT hand=%u amplitude=%.3f duration_ms=%u\n",hand,pulse.amplitude,pulse.duration_ms);
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(2));
        }
        if(stop.load()) {
            auto h=request("NFXQ");
            // Best-effort close; destructor closes socket even if peer is gone.
#ifdef _WIN32
            send(fd,reinterpret_cast<const char *>(h.data()),int(h.size()),0);
#else
            send(fd,h.data(),h.size(),MSG_NOSIGNAL | MSG_DONTWAIT);
#endif
        } else disconnected();
    }
};
std::mutex active_mutex;
Client *active_client=nullptr;
}

extern "C" void *meteor_tracking_start_v1(const char *port_text) {
    if(!port_text) return nullptr;
    char *end=nullptr; long port=std::strtol(port_text,&end,10);
    if(!*port_text || *end || port<1 || port>65535) return nullptr;
    auto *c=new Client;
#ifdef _WIN32
    WSADATA data;
    if (WSAStartup(MAKEWORD(2,2),&data)) { delete c; return nullptr; }
    c->winsock_started=true;
    c->fd=socket(AF_INET,SOCK_STREAM,IPPROTO_TCP);
    u_long nonblocking=1;
    if(c->fd==invalid_socket || ioctlsocket(c->fd,FIONBIO,&nonblocking)) {delete c; return nullptr;}
#else
    c->fd=socket(AF_INET,SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC,0);
    if(c->fd<0) { delete c; return nullptr; }
#endif
    sockaddr_in address{}; address.sin_family=AF_INET;
    address.sin_port=htons(uint16_t(port)); address.sin_addr.s_addr=htonl(INADDR_LOOPBACK);
    if(connect(c->fd,reinterpret_cast<sockaddr *>(&address),sizeof(address))) {
        pollfd item{c->fd,POLLOUT,0}; int error=0;
#ifdef _WIN32
        int size=sizeof(error);
        if(WSAGetLastError()!=WSAEWOULDBLOCK || poll(&item,1,2000)<=0 ||
            getsockopt(c->fd,SOL_SOCKET,SO_ERROR,reinterpret_cast<char *>(&error),&size) || error) {delete c; return nullptr;}
#else
        socklen_t size=sizeof(error);
        if(errno!=EINPROGRESS || poll(&item,1,2000)<=0 ||
            getsockopt(c->fd,SOL_SOCKET,SO_ERROR,&error,&size) || error) { delete c; return nullptr; }
#endif
    }
    int one=1; setsockopt(c->fd,IPPROTO_TCP,TCP_NODELAY,reinterpret_cast<const char *>(&one),sizeof(one));
    c->worker=std::thread(&Client::run,c);
    uint64_t deadline=now_ns()+2500000000;
    while(!c->ready.load() && !c->failed.load() && now_ns()<deadline)
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    if(!c->ready.load() || c->failed.load()) { delete c; return nullptr; }
    bool duplicate=false;
    { std::lock_guard<std::mutex> lock(active_mutex); duplicate=active_client!=nullptr; if(!duplicate) active_client=c; }
    if(duplicate) { delete c; return nullptr; }
    return c;
}
extern "C" int meteor_tracking_pose_v1(void *context,int64_t at_ns,float pose[7],uint64_t *sample_ns) {
    auto *c=static_cast<Client *>(context);
    if(!c || c->failed.load() || at_ns<=0 || !pose || !sample_ns) return 0;
    // The writer holds this only while copying the latest sample, never for I/O.
    // A try-lock here manufactured tracking loss during ordinary sample updates.
    std::lock_guard<std::mutex> lock(c->mutex);
    uint64_t now=now_ns();
    // No velocity/prediction yet. Do not extrapolate stale poses or answer
    // arbitrary historical/far-future queries with the latest sample.
    uint64_t query=uint64_t(at_ns), stamp=c->mapped_ns;
    if(!stamp || (stamp>now ? stamp-now : now-stamp)>250000000 ||
        (query>stamp ? query-stamp : stamp-query)>250000000) return 0;
    std::memcpy(pose,c->sample.pose.data(),7*sizeof(float)); *sample_ns=stamp; return 1;
}
extern "C" void meteor_tracking_stop_v1(void *context) {
    { std::lock_guard<std::mutex> lock(active_mutex); if(active_client==context) active_client=nullptr; }
    delete static_cast<Client *>(context);
}
// End the wire lane before the managed Windows runtime process is terminated.
// Keep the device-owned context alive until its ordinary destructor runs.
extern "C" void meteor_tracking_quiesce_v1() {
    std::lock_guard<std::mutex> lock(active_mutex);
    if (!active_client) return;
    active_client->stop.store(true);
    if (active_client->worker.joinable()) active_client->worker.join();
}
extern "C" int meteor_tracking_haptic_v1(unsigned hand,float amplitude,int64_t duration_ns) {
    if(hand>1 || !std::isfinite(amplitude) || amplitude<0 || amplitude>1 || duration_ns< -1) return 0;
    std::lock_guard<std::mutex> active_lock(active_mutex);
    Client *c=active_client;
    if(!c || c->failed.load() || c->stop.load()) return 0;
    std::unique_lock<std::mutex> lock(c->mutex,std::try_to_lock);
    uint64_t now=now_ns();
    if(!lock.owns_lock() || !c->controller_ns || now<c->controller_ns || now-c->controller_ns>250000000) return 0;
    MeteorHaptic h; h.hand=hand; h.received_ns=now;
    if(amplitude>0 && duration_ns!=0) {
        h.amplitude=std::min(amplitude,.5f);
        h.duration_ms=duration_ns<0 ? 50 : uint32_t(std::min<int64_t>(150,std::max<int64_t>(1,duration_ns/1000000)));
    }
    c->haptics[hand]=h; c->haptic_pending[hand]=true; return 1;
}
extern "C" int meteor_tracking_controller_v2(unsigned hand,int64_t at_ns,float poses[14],float values[4],uint32_t *buttons,uint32_t *flags,uint64_t *stamp) {
    if(hand>1 || at_ns<=0 || !poses || !values || !buttons || !flags || !stamp) return 0;
    *flags=0; *buttons=0; *stamp=0; for(int i=0;i<4;++i) values[i]=0;
    std::lock_guard<std::mutex> active_lock(active_mutex);
    Client *c=active_client;
    if(!c || c->failed.load()) return 0;
    // As with head poses, ordinary writer contention must not release all inputs.
    std::lock_guard<std::mutex> lock(c->mutex);
    uint64_t now=now_ns(),query=uint64_t(at_ns),sample=c->controller_ns;
    if(!sample || (sample>now ? sample-now : now-sample)>250000000 ||
        (query>sample ? query-sample : sample-query)>250000000) return 0;
    const auto &input=c->controllers.hands[hand];
    std::memcpy(poses,input.poses.data(),14*sizeof(float)); values[0]=input.trigger; values[1]=input.squeeze;
    values[2]=input.stick[0]; values[3]=input.stick[1]; *buttons=input.buttons;
    *flags=input.flags; *stamp=sample; return 1;
}
extern "C" int meteor_tracking_controller_v1(unsigned hand,int64_t at_ns,float poses[14],float values[2],uint32_t *flags,uint64_t *stamp) {
    if(!values) return 0;
    float all[4]{}; uint32_t buttons=0;
    int result=meteor_tracking_controller_v2(hand,at_ns,poses,all,&buttons,flags,stamp);
    values[0]=all[0]; values[1]=all[1]; return result;
}
// One hand's 26 joints (pcvr_meteor_hands.h order), position xyz and
// orientation xyzw each, in the floor-relative space the head uses. Flags bit 0
// means the joints are valid, bit 1 that they're estimated from a controller.
extern "C" int meteor_tracking_hand_v1(unsigned hand,int64_t at_ns,float joints[METEOR_HAND_JOINTS*7],uint32_t *flags,uint64_t *stamp) {
    if(hand>1 || at_ns<=0 || !joints || !flags || !stamp) return 0;
    *flags=0; *stamp=0;
    std::lock_guard<std::mutex> active_lock(active_mutex);
    Client *c=active_client;
    if(!c || c->failed.load()) return 0;
    std::lock_guard<std::mutex> lock(c->mutex);
    uint64_t now=now_ns(),query=uint64_t(at_ns),sample=c->hand_ns;
    if(!sample || (sample>now ? sample-now : now-sample)>250000000 ||
        (query>sample ? query-sample : sample-query)>250000000) return 0;
    const auto &input=c->hands.hands[hand];
    std::memcpy(joints,input.joints.data(),METEOR_HAND_JOINTS*7*sizeof(float));
    *flags=input.flags; *stamp=sample; return 1;
}
extern "C" int meteor_tracking_optics_v1(void *context,float eyes[22]) {
    auto *c=static_cast<Client *>(context);
    if(!c || !eyes || !c->ready.load() || c->failed.load() || !c->optics.epoch) return 0;
    // Immutable after worker readiness is published with release/acquire ordering.
    std::memcpy(eyes,c->optics.eyes.data(),22*sizeof(float)); return 1;
}
