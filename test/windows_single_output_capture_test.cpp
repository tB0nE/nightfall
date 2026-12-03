#include "src/platform/windows/single_output_capture_policy.h"
#include <cassert>

int main() {
  using platf::dxgi::single_output_capture_index;
  display_plan::plan_t plan;
  assert(!single_output_capture_index(plan));
  plan.frame_width=1920; plan.frame_height=1080;
  display_plan::screen_t disabled;
  disabled.label="primary";
  plan.screens.push_back(disabled);
  display_plan::screen_t secondary;
  secondary.label="secondary"; secondary.enabled=true;
  secondary.width=2560; secondary.height=1440;
  secondary.frame_w=1920; secondary.frame_h=1080;
  plan.screens.push_back(secondary);
  // The selected target need not be the first/primary monitor. Encoder scaling
  // is safe when its tile still fills the entire negotiated frame.
  assert(single_output_capture_index(plan)==1);
  plan.screens[1].is_virtual=true;
  assert(single_output_capture_index(plan)==1);
  plan.screens[0]=secondary;
  assert(!single_output_capture_index(plan));
  plan.screens[0].enabled=false;
  plan.screens[1].frame_y=2;
  assert(!single_output_capture_index(plan));
  plan.screens[1].frame_y=0;
  plan.frame_height=1200;
  assert(!single_output_capture_index(plan));
}
