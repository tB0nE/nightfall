#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <iostream>
#include <map>
#include <string>
#include <vector>
#include <fstream>

static std::string quoted(const wchar_t *value) {
    int size=WideCharToMultiByte(CP_UTF8,0,value,-1,nullptr,0,nullptr,nullptr);
    std::string utf8(size,'\0');WideCharToMultiByte(CP_UTF8,0,value,-1,utf8.data(),size,nullptr,nullptr);
    std::string out="\"";
    for(char c:utf8){if(!c)break;if(c=='\\'||c=='\"')out+='\\';if((unsigned char)c>=32)out+=c;}
    return out+'\"';
}
struct Color {bool known=false,supported=false,enabled=false,v2=false;LUID adapter{};UINT32 target=0;};
struct AdvancedColor2 {DISPLAYCONFIG_DEVICE_INFO_HEADER header{};UINT32 flags=0;DISPLAYCONFIG_COLOR_ENCODING encoding{};UINT32 bits=0,mode=0;};
int topology(const char *command,const char *file) {
    UINT32 count[3]={0x4e46544f,0,0};
    if(std::string(command)=="--save-topology") {
        LONG e=GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS,&count[1],&count[2]);if(e)return e;
        std::vector<DISPLAYCONFIG_PATH_INFO> p(count[1]);std::vector<DISPLAYCONFIG_MODE_INFO> m(count[2]);
        e=QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS,&count[1],p.data(),&count[2],m.data(),nullptr);if(e)return e;
        std::ofstream f(file,std::ios::binary);f.write((char*)count,sizeof(count));f.write((char*)p.data(),count[1]*sizeof(p[0]));f.write((char*)m.data(),count[2]*sizeof(m[0]));return f?0:1;
    }
    std::ifstream f(file,std::ios::binary);f.read((char*)count,sizeof(count));
    if(!f||count[0]!=0x4e46544f||count[1]>64||count[2]>256)return 1;
    std::vector<DISPLAYCONFIG_PATH_INFO> p(count[1]);std::vector<DISPLAYCONFIG_MODE_INFO> m(count[2]);
    f.read((char*)p.data(),count[1]*sizeof(p[0]));f.read((char*)m.data(),count[2]*sizeof(m[0]));if(!f)return 1;
    return SetDisplayConfig(count[1],p.data(),count[2],m.data(),SDC_APPLY|SDC_USE_SUPPLIED_DISPLAY_CONFIG|SDC_ALLOW_CHANGES);
}
int main(int argc,char **argv) {
    SetConsoleOutputCP(CP_UTF8);
    if(argc==6&&std::string(argv[1])=="--set-mode") {
        std::wstring name;for(const char *s=argv[2];*s;++s)name.push_back(*s);
        const int w=atoi(argv[3]),h=atoi(argv[4]),hz=atoi(argv[5]);
        if(w<320||w>8192||h<240||h>8192||hz<24||hz>500)return 2;
        DEVMODEW mode{};mode.dmSize=sizeof(mode);
        if(!EnumDisplaySettingsExW(name.c_str(),ENUM_CURRENT_SETTINGS,&mode,0))return 3;
        mode.dmFields=DM_PELSWIDTH|DM_PELSHEIGHT|DM_DISPLAYFREQUENCY;
        mode.dmPelsWidth=w;mode.dmPelsHeight=h;mode.dmDisplayFrequency=hz;
        return ChangeDisplaySettingsExW(name.c_str(),&mode,nullptr,0,nullptr);
    }
    if(argc==3&&(std::string(argv[1])=="--save-topology"||std::string(argv[1])=="--restore-topology"))return topology(argv[1],argv[2]);
    std::map<std::wstring,Color> colors;
    UINT32 np=0,nm=0;
    if(GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS,&np,&nm)==ERROR_SUCCESS){
        std::vector<DISPLAYCONFIG_PATH_INFO> paths(np);std::vector<DISPLAYCONFIG_MODE_INFO> modes(nm);
        if(QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS,&np,paths.data(),&nm,modes.data(),nullptr)==ERROR_SUCCESS){
            for(UINT32 i=0;i<np;++i){
                const auto &p=paths[i];DISPLAYCONFIG_SOURCE_DEVICE_NAME source{};
                source.header={DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME,sizeof(source),p.sourceInfo.adapterId,p.sourceInfo.id};
                if(DisplayConfigGetDeviceInfo(&source.header)!=ERROR_SUCCESS)continue;
                DISPLAYCONFIG_GET_ADVANCED_COLOR_INFO info{};
                info.header={DISPLAYCONFIG_DEVICE_INFO_GET_ADVANCED_COLOR_INFO,sizeof(info),p.targetInfo.adapterId,p.targetInfo.id};
                Color c;c.adapter=p.targetInfo.adapterId;c.target=p.targetInfo.id;
                AdvancedColor2 info2;info2.header={static_cast<DISPLAYCONFIG_DEVICE_INFO_TYPE>(15),sizeof(info2),p.targetInfo.adapterId,p.targetInfo.id};
                c.v2=DisplayConfigGetDeviceInfo(&info2.header)==ERROR_SUCCESS;
                c.known=c.v2 || DisplayConfigGetDeviceInfo(&info.header)==ERROR_SUCCESS;
                if(c.v2){c.supported=(info2.flags&(1u<<4))!=0;c.enabled=(info2.flags&(1u<<5))!=0;}
                else if(c.known){c.supported=info.advancedColorSupported;c.enabled=info.advancedColorEnabled;}
                colors[source.viewGdiDeviceName]=c;
            }
        }
    }
    if(argc==4&&std::string(argv[1])=="--set-hdr"){
        const std::string setting=argv[3];if(setting!="on"&&setting!="off")return 2;
        std::wstring requested;for(const char *s=argv[2];*s;++s)requested.push_back(*s);
        const auto found=colors.find(requested);if(found==colors.end())return 3;
        const auto &c=found->second;if(!c.known||!c.supported)return 2;
        DISPLAYCONFIG_SET_ADVANCED_COLOR_STATE state{};
        state.header={DISPLAYCONFIG_DEVICE_INFO_SET_ADVANCED_COLOR_STATE,sizeof(state),c.adapter,c.target};
        state.enableAdvancedColor=setting=="on";
        return DisplayConfigSetDeviceInfo(&state.header);
    }
    std::cout<<"[";bool first=true;
    for(DWORD i=0;;++i){
        DISPLAY_DEVICEW dev{};dev.cb=sizeof(dev);
        if(!EnumDisplayDevicesW(nullptr,i,&dev,0))break;
        DISPLAY_DEVICEW monitor{};monitor.cb=sizeof(monitor);EnumDisplayDevicesW(dev.DeviceName,0,&monitor,0);
        DEVMODEW mode{};mode.dmSize=sizeof(mode);
        const bool active=(dev.StateFlags&DISPLAY_DEVICE_ATTACHED_TO_DESKTOP)!=0;
        const bool has_mode=EnumDisplaySettingsExW(dev.DeviceName,active?ENUM_CURRENT_SETTINGS:ENUM_REGISTRY_SETTINGS,&mode,0)!=0;
        const auto color=colors.find(dev.DeviceName);
        if(!first)std::cout<<",";first=false;
        std::cout<<"{\"name\":"<<quoted(dev.DeviceName)<<",\"adapter\":"<<quoted(dev.DeviceString)
                 <<",\"monitor\":"<<quoted(monitor.DeviceString)<<",\"monitor_id\":"<<quoted(monitor.DeviceID)
                 <<",\"active\":"<<(active?"true":"false")<<",\"os_primary\":"<<((dev.StateFlags&DISPLAY_DEVICE_PRIMARY_DEVICE)?"true":"false")
                 <<",\"x\":"<<mode.dmPosition.x<<",\"y\":"<<mode.dmPosition.y<<",\"width\":"<<mode.dmPelsWidth
                 <<",\"height\":"<<mode.dmPelsHeight<<",\"hz\":"<<mode.dmDisplayFrequency<<",\"mode_known\":"<<(has_mode?"true":"false");
        if(color!=colors.end()&&color->second.known){const auto &c=color->second;
            std::cout<<",\"hdr_api\":\""<<(c.v2?"advanced_color_v2":"legacy")<<"\",\"hdr_supported\":"<<(c.supported?"true":"false")<<",\"hdr_enabled\":"<<(c.enabled?"true":"false")
                     <<",\"target_adapter_high\":"<<c.adapter.HighPart<<",\"target_adapter_low\":"<<c.adapter.LowPart<<",\"target_id\":"<<c.target;
        }else std::cout<<",\"hdr_supported\":null,\"hdr_enabled\":null";
        std::cout<<"}";
    }
    std::cout<<"]\n";
}
