#pragma once
#ifdef __ANDROID__
#include <functional>
#include <memory>
#include <cstdint>

struct DisplayPacerState;
// Java owns the Choreographer Looper lifecycle. Registry tokens and weak
// callbacks prevent a delayed Java callback from accessing a retired codec.
class AndroidDisplayPacer {
public:
    ~AndroidDisplayPacer();
    bool start(std::function<void(int64_t)> tick);
    void stop();
private:
    std::shared_ptr<DisplayPacerState> state_;
    int64_t token_=0;
    void *object_=nullptr;
};
#endif
