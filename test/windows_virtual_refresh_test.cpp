// Host header regression checks, compiled with the Windows host's UCRT64 toolchain.
#include "src/virtual_display_modes.h"
#include "src/platform/windows/virtual_display_refresh_policy.h"
#include <cassert>
#include <iostream>

int main() {
    using namespace virtual_display_modes;
    for (const int hz : {240, 360, 480, 1000}) {
        const auto first = std::string("2560x1440@") + std::to_string(hz);
        assert(parse(first, 1));
        auto rates = refreshes(first, 1);
        assert(refresh(rates, 0) == hz);
        assert(parse(first + ",1920x1080", 2));
        rates = refreshes(first + ",1920x1080", 2);
        assert(refresh(rates, 0) == hz && refresh(rates, 1) == 0);
        rates = refreshes("2560x1440," + first, 2);
        assert(refresh(rates, 0) == 0 && refresh(rates, 1) == hz);
        const auto fixed = VDISPLAY::policy::resolve_creation_refresh(hz * 1000u, hz * 1000u, 1, 1440, 26200);
        assert(fixed.requested_millihz == hz * 1000u);
    }
    assert(refreshes("2560x1440,1920x1080", 2).empty());
    const auto host_default = VDISPLAY::policy::resolve_creation_refresh(72000, 72000, 4, 1440, 26200);
    assert(host_default.requested_millihz == 288000);
    const auto old_windows = VDISPLAY::policy::resolve_creation_refresh(1000000, 1000000, 1, 1440, 26000);
    assert(old_windows.requested_millihz == 694444);
    assert(old_windows.descriptor_millihz == 694444);
    for (const auto invalid : {"2560x1440@0", "2560x1440@23", "2560x1440@1001", "2560x1440@360hz", "2560x1440@360,"}) {
        assert(!parse(invalid, 1));
    }
    assert(!parse("2560x1440@240", 2));
    std::cout << "Windows refresh: requested rates, independent defaults, 4x host rate and pre-24H2 cap passed\n";
}
