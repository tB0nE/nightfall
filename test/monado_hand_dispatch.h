#pragma once
// Hand joints for Meteor's Linux runtime (pcvr-hand-tracking.md, stage C).
// The Touch controllers also answer XR_EXT_hand_tracking with the 26 joints the
// headset sends (NFXK), so xrizer builds SteamVR's hand skeleton from them, as
// it does with WiVRn. Only when Meteor sets METEOR_XR_HAND_JOINTS (the headset
// said it sends joints); otherwise the controllers are unchanged.
// Included after monado_controller_dispatch.h, which opens the bridge.
#include <math.h>

#define METEOR_HAND_JOINT_COUNT 26

struct meteor_hand_bridge {
    int (*query)(unsigned,int64_t,float *,uint32_t *,uint64_t *);
    unsigned hand;
    enum xrt_input_name unobstructed, conforming;
};

// Whether a controller of this kind gets the two hand-tracking inputs.
static bool meteor_hand_wanted(enum xrt_device_name name) {
    return name==XRT_DEVICE_TOUCH_CONTROLLER && getenv("METEOR_XR_CONTROLLERS") && getenv("METEOR_XR_HAND_JOINTS");
}

// Names the inputs at `first` and `first + 1` and looks up the bridge's joints.
// False leaves the controller without hand tracking.
static bool meteor_hand_initialize(struct meteor_hand_bridge *h,const struct meteor_controller_bridge *b,
        struct xrt_device *device,enum xrt_device_type type,uint32_t first) {
    memset(h,0,sizeof(*h));
    h->hand=type==XRT_DEVICE_TYPE_LEFT_HAND_CONTROLLER ? 0 : 1;
    h->unobstructed=h->hand==0 ? XRT_INPUT_HT_UNOBSTRUCTED_LEFT : XRT_INPUT_HT_UNOBSTRUCTED_RIGHT;
    h->conforming=h->hand==0 ? XRT_INPUT_HT_CONFORMING_LEFT : XRT_INPUT_HT_CONFORMING_RIGHT;
    device->inputs[first].name=h->unobstructed; device->inputs[first].active=true;
    device->inputs[first+1].name=h->conforming; device->inputs[first+1].active=true;
    if(!b->module) return false;
    void *symbol=meteor_controller_symbol(b->module,"meteor_tracking_hand_v1");
    memcpy(&h->query,&symbol,sizeof(h->query));
    return h->query!=NULL;
}

// meteor_controller_update() clears every input it doesn't know.
static void meteor_hand_keep_inputs(const struct meteor_hand_bridge *h,struct xrt_device *device) {
    for(uint32_t i=0;i<device->input_count;++i)
        if(device->inputs[i].name==h->unobstructed || device->inputs[i].name==h->conforming) device->inputs[i].active=true;
}

static bool meteor_hand_joints_valid(const float *joints) {
    for(int k=0;k<METEOR_HAND_JOINT_COUNT*7;++k) if(!isfinite(joints[k])) return false;
    return true;
}

// Fills `out` from the bridge's joints (stage space, position xyz then
// orientation xyzw each): the wrist as the hand pose, every joint relative to it.
// Joints from the hand itself answer the unobstructed input, joints estimated
// from a held controller (flags bit 1) the conforming one; otherwise inactive.
static void meteor_hand_fill(const float *joints,uint32_t flags,bool conforming,struct xrt_hand_joint_set *out) {
    memset(out,0,sizeof(*out));
    if(!(flags&1) || ((flags&2)!=0)!=conforming || !meteor_hand_joints_valid(joints)) return;
    const enum xrt_space_relation_flags tracked=(enum xrt_space_relation_flags)(XRT_SPACE_RELATION_ORIENTATION_VALID_BIT|
        XRT_SPACE_RELATION_POSITION_VALID_BIT|XRT_SPACE_RELATION_ORIENTATION_TRACKED_BIT|XRT_SPACE_RELATION_POSITION_TRACKED_BIT);
    struct xrt_pose poses[METEOR_HAND_JOINT_COUNT];
    for(int i=0;i<METEOR_HAND_JOINT_COUNT;++i) {
        const float *p=joints+i*7;
        poses[i].position=(struct xrt_vec3){p[0],p[1],p[2]};
        poses[i].orientation=(struct xrt_quat){p[3],p[4],p[5],p[6]};
        math_quat_normalize(&poses[i].orientation);
    }
    struct xrt_pose wrist_inverse;
    math_pose_invert(&poses[XRT_HAND_JOINT_WRIST],&wrist_inverse);
    out->hand_pose.pose=poses[XRT_HAND_JOINT_WRIST];
    out->hand_pose.relation_flags=tracked;
    for(int i=0;i<METEOR_HAND_JOINT_COUNT;++i) {
        struct xrt_hand_joint_value *v=&out->values.hand_joint_set_default[i];
        math_pose_transform(&wrist_inverse,&poses[i],&v->relation.pose);
        v->relation.relation_flags=tracked;
        // The headset doesn't send radii; about a finger's thickness, thinner at the tips.
        v->radius=(i==XRT_HAND_JOINT_THUMB_TIP || i==XRT_HAND_JOINT_INDEX_TIP || i==XRT_HAND_JOINT_MIDDLE_TIP ||
            i==XRT_HAND_JOINT_RING_TIP || i==XRT_HAND_JOINT_LITTLE_TIP) ? 0.006f : 0.009f;
    }
    out->is_active=true;
}

static xrt_result_t meteor_hand_get(const struct meteor_hand_bridge *h,enum xrt_input_name name,int64_t at_ns,
        struct xrt_hand_joint_set *out,int64_t *out_timestamp_ns) {
    if(name!=h->unobstructed && name!=h->conforming) return XRT_ERROR_INPUT_UNSUPPORTED;
    memset(out,0,sizeof(*out)); *out_timestamp_ns=at_ns;
    float joints[METEOR_HAND_JOINT_COUNT*7]; uint32_t flags=0; uint64_t stamp=0;
    if(!h->query || !h->query(h->hand,at_ns,joints,&flags,&stamp)) return XRT_SUCCESS;
    meteor_hand_fill(joints,flags,name==h->conforming,out);
    if(out->is_active && stamp) *out_timestamp_ns=(int64_t)stamp;
    return XRT_SUCCESS;
}
