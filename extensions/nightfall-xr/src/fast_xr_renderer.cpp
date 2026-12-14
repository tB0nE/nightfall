#include "fast_xr_renderer.h"

#include <godot_cpp/core/class_db.hpp>

using namespace godot;

std::mutex NightfallXrRenderer::reference_change_mutex;
std::vector<Dictionary> NightfallXrRenderer::reference_changes;

NightfallXrRenderer::NightfallXrRenderer() {}
NightfallXrRenderer::~NightfallXrRenderer() {
	shutdown();
}

void NightfallXrRenderer::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_frame_timing_callback", "callback"), &NightfallXrRenderer::set_frame_timing_callback);
	ClassDB::bind_method(D_METHOD("sample_predicted_display_timing"), &NightfallXrRenderer::sample_predicted_display_timing);
	ClassDB::bind_method(D_METHOD("set_frame_source_callback", "callback"), &NightfallXrRenderer::set_frame_source_callback);
	ClassDB::bind_method(D_METHOD("set_frame_latch_callback", "callback"), &NightfallXrRenderer::set_frame_latch_callback);
	ClassDB::bind_method(D_METHOD("set_screen_options", "crop", "key"), &NightfallXrRenderer::set_screen_options);
	ClassDB::bind_method(D_METHOD("set_crt_mode", "mode"), &NightfallXrRenderer::set_crt_mode);
	ClassDB::bind_method(D_METHOD("consume_reference_space_changes"), &NightfallXrRenderer::consume_reference_space_changes);
	ClassDB::bind_method(D_METHOD("set_presentation_suspended", "suspended"), &NightfallXrRenderer::set_presentation_suspended);
	ClassDB::bind_method(D_METHOD("register_provider"), &NightfallXrRenderer::register_provider);
	ClassDB::bind_method(D_METHOD("start", "video_width", "video_height"), &NightfallXrRenderer::start);
	ClassDB::bind_method(D_METHOD("stop_stream"), &NightfallXrRenderer::stop_stream);
	ClassDB::bind_method(D_METHOD("shutdown"), &NightfallXrRenderer::shutdown);
	ClassDB::bind_method(D_METHOD("stop"), &NightfallXrRenderer::stop);
	ClassDB::bind_method(D_METHOD("is_started"), &NightfallXrRenderer::is_started);
	ClassDB::bind_method(D_METHOD("has_rendered_frame"), &NightfallXrRenderer::has_rendered_frame);
	ClassDB::bind_method(D_METHOD("has_stale_eye_layer"), &NightfallXrRenderer::has_stale_eye_layer);
	ClassDB::bind_method(D_METHOD("consume_pending_resize_failure"), &NightfallXrRenderer::consume_pending_resize_failure);
	ClassDB::bind_method(D_METHOD("supports_cylinder"), &NightfallXrRenderer::supports_cylinder);
	ClassDB::bind_method(D_METHOD("supports_equirect"), &NightfallXrRenderer::supports_equirect);
	ClassDB::bind_method(D_METHOD("set_sphere_band", "upper", "lower"), &NightfallXrRenderer::set_sphere_band);
	ClassDB::bind_method(D_METHOD("supports_compositor_sharpening"), &NightfallXrRenderer::supports_compositor_sharpening);
	ClassDB::bind_method(D_METHOD("set_geometry", "transform", "width", "height", "curvature", "radius", "central_angle", "sort_order", "bezel_enabled"), &NightfallXrRenderer::set_geometry);
	ClassDB::bind_method(D_METHOD("set_compositor_sharpening", "mode"), &NightfallXrRenderer::set_compositor_sharpening);
	ClassDB::bind_method(D_METHOD("submit_frame", "new_frame", "oes_texture_id", "depth_texture_id", "depth_guide_texture_id", "tex_matrix", "distance", "quad_width", "head_locked", "separation", "eye_swap", "passthrough", "oes_fence", "stereo_mode", "depth_revision", "color_transfer_type", "convergence", "brightness", "contrast", "gamma", "depth_process_stage"), &NightfallXrRenderer::submit_frame, DEFVAL(0), DEFVAL(0), DEFVAL(0), DEFVAL(0.5), DEFVAL(0.0), DEFVAL(1.0), DEFVAL(1.0), DEFVAL(5));
	ClassDB::bind_method(D_METHOD("set_depth_sync", "enabled", "delay_frames"), &NightfallXrRenderer::set_depth_sync);
	ClassDB::bind_method(D_METHOD("set_depth_refinement", "alignment", "cleanup"), &NightfallXrRenderer::set_depth_refinement);
	ClassDB::bind_method(D_METHOD("upload_overlay", "pixels", "width", "height"), &NightfallXrRenderer::upload_overlay);
	ClassDB::bind_method(D_METHOD("set_overlay_source", "texture_id", "top_down"), &NightfallXrRenderer::set_overlay_source);
	ClassDB::bind_method(D_METHOD("set_overlay_visible", "visible"), &NightfallXrRenderer::set_overlay_visible);
	ClassDB::bind_method(D_METHOD("set_overlay_message_height", "height"), &NightfallXrRenderer::set_overlay_message_height);
	ClassDB::bind_method(D_METHOD("request_crop_sample"), &NightfallXrRenderer::request_crop_sample);
	ClassDB::bind_method(D_METHOD("consume_crop_sample"), &NightfallXrRenderer::consume_crop_sample);
	ClassDB::bind_method(D_METHOD("request_ambient_sample"), &NightfallXrRenderer::request_ambient_sample);
	ClassDB::bind_method(D_METHOD("consume_ambient_sample"), &NightfallXrRenderer::consume_ambient_sample);
	ClassDB::bind_method(D_METHOD("get_warp_gpu_ms"), &NightfallXrRenderer::get_warp_gpu_ms);
	ClassDB::bind_method(D_METHOD("set_debug_solid_color", "enabled"), &NightfallXrRenderer::set_debug_solid_color);
	ClassDB::bind_method(D_METHOD("set_primary_crop", "crop"), &NightfallXrRenderer::set_primary_crop);
	ClassDB::bind_method(D_METHOD("set_secondary_screens", "screens"), &NightfallXrRenderer::set_secondary_screens);
	ClassDB::bind_method(D_METHOD("get_secondary_screen_count"), &NightfallXrRenderer::get_secondary_screen_count);
}

void NightfallXrRenderer::set_frame_timing_callback(const Callable &callback) {
	std::lock_guard<std::mutex> lock(frame_timing_mutex);
	frame_timing_callback = callback;
	frame_timing_copied_pts.store(0);
	frame_timing_enabled.store(callback.is_valid());
}

int64_t NightfallXrRenderer::trace_native_frame(int stage, int64_t pts) {
	if (!frame_timing_enabled.load()) return 0;
	Callable callback;
	{
		std::lock_guard<std::mutex> lock(frame_timing_mutex);
		callback = frame_timing_callback;
	}
	if (!callback.is_valid()) return 0;
	Array args;
	args.push_back(stage);
	args.push_back(pts);
	return callback.callv(args);
}

void NightfallXrRenderer::set_frame_source_callback(const Callable &callback) {
	std::lock_guard<std::mutex> lock(frame_source_mutex);
	frame_source_callback=callback;
	frame_source_enabled.store(callback.is_valid());
}

void NightfallXrRenderer::set_frame_latch_callback(const Callable &callback) {
	std::lock_guard<std::mutex> lock(frame_source_mutex);
	frame_latch_callback=callback;
	frame_latch_enabled.store(callback.is_valid());
}

Dictionary NightfallXrRenderer::latch_frame_source() {
	Callable callback;
	{
		std::lock_guard<std::mutex> lock(frame_source_mutex);
		callback=frame_latch_callback;
	}
	return callback.is_valid() ? Dictionary(callback.callv(Array())) : Dictionary();
}

Dictionary NightfallXrRenderer::latest_frame_source() {
	if (!frame_source_enabled.load()) return Dictionary();
	Callable callback;
	{
		std::lock_guard<std::mutex> lock(frame_source_mutex);
		callback=frame_source_callback;
	}
	if (!callback.is_valid()) return Dictionary();
	return callback.callv(Array());
}

// Trivial pass-throughs -- see include/fast_xr_renderer.h for why these
// are declared at all.
Dictionary NightfallXrRenderer::_get_requested_extensions(uint64_t p_xr_version) {
	return OpenXRExtensionWrapper::_get_requested_extensions(p_xr_version);
}

uint64_t NightfallXrRenderer::_set_system_properties_and_get_next_pointer(void *p_next_pointer) {
	return OpenXRExtensionWrapper::_set_system_properties_and_get_next_pointer(p_next_pointer);
}

uint64_t NightfallXrRenderer::_set_instance_create_info_and_get_next_pointer(uint64_t p_xr_version, void *p_next_pointer) {
	return OpenXRExtensionWrapper::_set_instance_create_info_and_get_next_pointer(p_xr_version, p_next_pointer);
}

uint64_t NightfallXrRenderer::_set_session_create_and_get_next_pointer(void *p_next_pointer) {
	return OpenXRExtensionWrapper::_set_session_create_and_get_next_pointer(p_next_pointer);
}

uint64_t NightfallXrRenderer::_set_swapchain_create_info_and_get_next_pointer(void *p_next_pointer) {
	return OpenXRExtensionWrapper::_set_swapchain_create_info_and_get_next_pointer(p_next_pointer);
}

uint64_t NightfallXrRenderer::_set_hand_joint_locations_and_get_next_pointer(int32_t p_hand_index, void *p_next_pointer) {
	return OpenXRExtensionWrapper::_set_hand_joint_locations_and_get_next_pointer(p_hand_index, p_next_pointer);
}

uint64_t NightfallXrRenderer::_set_projection_views_and_get_next_pointer(int32_t p_view_index, void *p_next_pointer) {
	return OpenXRExtensionWrapper::_set_projection_views_and_get_next_pointer(p_view_index, p_next_pointer);
}

uint64_t NightfallXrRenderer::_set_frame_wait_info_and_get_next_pointer(void *p_next_pointer) {
	return OpenXRExtensionWrapper::_set_frame_wait_info_and_get_next_pointer(p_next_pointer);
}

uint64_t NightfallXrRenderer::_set_frame_end_info_and_get_next_pointer(void *p_next_pointer) {
	return OpenXRExtensionWrapper::_set_frame_end_info_and_get_next_pointer(p_next_pointer);
}

uint64_t NightfallXrRenderer::_set_projection_layer_and_get_next_pointer(void *p_next_pointer) {
	return OpenXRExtensionWrapper::_set_projection_layer_and_get_next_pointer(p_next_pointer);
}

uint64_t NightfallXrRenderer::_set_view_locate_info_and_get_next_pointer(void *p_next_pointer) {
	return OpenXRExtensionWrapper::_set_view_locate_info_and_get_next_pointer(p_next_pointer);
}

uint64_t NightfallXrRenderer::_set_reference_space_create_info_and_get_next_pointer(int32_t p_reference_space_type, void *p_next_pointer) {
	return OpenXRExtensionWrapper::_set_reference_space_create_info_and_get_next_pointer(p_reference_space_type, p_next_pointer);
}

void NightfallXrRenderer::_prepare_view_configuration(int32_t p_view_count) {
	OpenXRExtensionWrapper::_prepare_view_configuration(p_view_count);
}

uint64_t NightfallXrRenderer::_set_view_configuration_and_get_next_pointer(uint32_t p_view, void *p_next_pointer) {
	return OpenXRExtensionWrapper::_set_view_configuration_and_get_next_pointer(p_view, p_next_pointer);
}

void NightfallXrRenderer::_print_view_configuration_info(int32_t p_view) const {
	OpenXRExtensionWrapper::_print_view_configuration_info(p_view);
}

PackedStringArray NightfallXrRenderer::_get_suggested_tracker_names() {
	return OpenXRExtensionWrapper::_get_suggested_tracker_names();
}

void NightfallXrRenderer::_on_register_metadata(OpenXRInteractionProfileMetadata *p_interaction_profile_metadata) {
	OpenXRExtensionWrapper::_on_register_metadata(p_interaction_profile_metadata);
}

void NightfallXrRenderer::_on_before_instance_created() {
	OpenXRExtensionWrapper::_on_before_instance_created();
}

void NightfallXrRenderer::_on_instance_created(uint64_t p_instance) {
	OpenXRExtensionWrapper::_on_instance_created(p_instance);
}

void NightfallXrRenderer::_on_instance_destroyed() {
	OpenXRExtensionWrapper::_on_instance_destroyed();
}

void NightfallXrRenderer::_on_session_created(uint64_t p_session) {
	OpenXRExtensionWrapper::_on_session_created(p_session);
}

void NightfallXrRenderer::_on_process() {
	OpenXRExtensionWrapper::_on_process();
}

Dictionary NightfallXrRenderer::sample_predicted_display_timing() {
	Dictionary result;
#ifdef __ANDROID__
	// Called only by the diagnostic probe's main-thread _process, after
	// Godot's xrWaitFrame. Composition providers do not receive _on_process.
	// Do not read the main-thread frame_state from the render thread.
	if (frame_timing_enabled.load()) {
		const auto api = get_openxr_api();
		const int64_t display_time = api->get_predicted_display_time();
		trace_native_frame(8, display_time);
		// Godot exposes next_frame_time = predictedTime + predictedPeriod.
		trace_native_frame(9, api->get_next_frame_time() - display_time);
		result["target"]=display_time;
		result["period"]=api->get_next_frame_time() - display_time;
	}
#endif
	return result;
}

void NightfallXrRenderer::_on_sync_actions() {
	OpenXRExtensionWrapper::_on_sync_actions();
}

void NightfallXrRenderer::_on_main_swapchains_created() {
	OpenXRExtensionWrapper::_on_main_swapchains_created();
}

void NightfallXrRenderer::_on_pre_draw_viewport(const RID &p_viewport) {
	OpenXRExtensionWrapper::_on_pre_draw_viewport(p_viewport);
}

void NightfallXrRenderer::_on_post_draw_viewport(const RID &p_viewport) {
	OpenXRExtensionWrapper::_on_post_draw_viewport(p_viewport);
}

void NightfallXrRenderer::_on_session_destroyed() {
	OpenXRExtensionWrapper::_on_session_destroyed();
}

void NightfallXrRenderer::_on_state_idle() {
	OpenXRExtensionWrapper::_on_state_idle();
}

void NightfallXrRenderer::_on_state_ready() {
	OpenXRExtensionWrapper::_on_state_ready();
}

void NightfallXrRenderer::_on_state_synchronized() {
	OpenXRExtensionWrapper::_on_state_synchronized();
}

void NightfallXrRenderer::_on_state_visible() {
	OpenXRExtensionWrapper::_on_state_visible();
}

void NightfallXrRenderer::_on_state_focused() {
	OpenXRExtensionWrapper::_on_state_focused();
}

void NightfallXrRenderer::_on_state_stopping() {
	OpenXRExtensionWrapper::_on_state_stopping();
}

void NightfallXrRenderer::_on_state_loss_pending() {
	OpenXRExtensionWrapper::_on_state_loss_pending();
}

void NightfallXrRenderer::_on_state_exiting() {
	OpenXRExtensionWrapper::_on_state_exiting();
}

Array NightfallXrRenderer::consume_reference_space_changes() {
	Array ready;
#ifdef __ANDROID__
	const int64_t now = get_openxr_api()->get_predicted_display_time();
	std::lock_guard<std::mutex> lock(reference_change_mutex);
	std::vector<Dictionary> remaining;
	for (int i=0; i<reference_changes.size(); i++) {
		Dictionary change=reference_changes[i];
		if ((int64_t)change["time"] <= now) ready.append(change); else remaining.push_back(change);
	}
	reference_changes=remaining;
#endif
	return ready;
}

void NightfallXrRenderer::track_reference_space_event(const void *p_event) {
#ifdef __ANDROID__
	const XrEventDataBuffer *event = static_cast<const XrEventDataBuffer *>(p_event);
	if (event && event->type == XR_TYPE_EVENT_DATA_REFERENCE_SPACE_CHANGE_PENDING) {
		const auto *change = reinterpret_cast<const XrEventDataReferenceSpaceChangePending *>(event);
		if (change->referenceSpaceType != XR_REFERENCE_SPACE_TYPE_STAGE && change->referenceSpaceType != XR_REFERENCE_SPACE_TYPE_LOCAL && change->referenceSpaceType != XR_REFERENCE_SPACE_TYPE_LOCAL_FLOOR_EXT) return;
		Dictionary data;
		data["time"] = (int64_t)change->changeTime;
		data["valid"] = bool(change->poseValid);
		data["space"] = change->referenceSpaceType == XR_REFERENCE_SPACE_TYPE_STAGE ? "stage" : change->referenceSpaceType == XR_REFERENCE_SPACE_TYPE_LOCAL ? "local" : "local_floor";
		const auto &p = change->poseInPreviousSpace;
		if (change->poseValid) data["previous_from_new"] = Transform3D(Basis(Quaternion(p.orientation.x,p.orientation.y,p.orientation.z,p.orientation.w)), Vector3(p.position.x,p.position.y,p.position.z));
		std::lock_guard<std::mutex> lock(reference_change_mutex);
		reference_changes.push_back(data);
	}
#endif
}

bool NightfallXrRenderer::_on_event_polled(const void *p_event) {
	return OpenXRExtensionWrapper::_on_event_polled(p_event);
}

uint64_t NightfallXrRenderer::_set_viewport_composition_layer_and_get_next_pointer(const void *p_layer, const Dictionary &p_property_values, void *p_next_pointer) {
	return OpenXRExtensionWrapper::_set_viewport_composition_layer_and_get_next_pointer(p_layer, p_property_values, p_next_pointer);
}

TypedArray<Dictionary> NightfallXrRenderer::_get_viewport_composition_layer_extension_properties() {
	return OpenXRExtensionWrapper::_get_viewport_composition_layer_extension_properties();
}

Dictionary NightfallXrRenderer::_get_viewport_composition_layer_extension_property_defaults() {
	return OpenXRExtensionWrapper::_get_viewport_composition_layer_extension_property_defaults();
}

void NightfallXrRenderer::_on_viewport_composition_layer_destroyed(const void *p_layer) {
	OpenXRExtensionWrapper::_on_viewport_composition_layer_destroyed(p_layer);
}

uint64_t NightfallXrRenderer::_set_android_surface_swapchain_create_info_and_get_next_pointer(const Dictionary &p_property_values, void *p_next_pointer) {
	return OpenXRExtensionWrapper::_set_android_surface_swapchain_create_info_and_get_next_pointer(p_property_values, p_next_pointer);
}

#ifndef __ANDROID__
// Desktop/editor build: OpenXR-on-GLES swapchain submission is Quest-only.
// The Linux target stays on Godot's existing composition-layer path, so this
// class simply reports unavailable rather than link against EGL/OpenXR.
bool NightfallXrRenderer::register_provider() { return false; }
bool NightfallXrRenderer::start(int, int) { return false; }
void NightfallXrRenderer::stop_stream() {}
void NightfallXrRenderer::shutdown() {}
void NightfallXrRenderer::stop() {}
bool NightfallXrRenderer::is_started() const { return false; }
bool NightfallXrRenderer::has_rendered_frame() const { return false; }
bool NightfallXrRenderer::has_stale_eye_layer() const { return false; }
bool NightfallXrRenderer::consume_pending_resize_failure() { return false; }
bool NightfallXrRenderer::supports_cylinder() const { return false; }
bool NightfallXrRenderer::supports_equirect() const { return false; }
void NightfallXrRenderer::set_sphere_band(float, float) {}
bool NightfallXrRenderer::supports_compositor_sharpening() const { return false; }
void NightfallXrRenderer::set_geometry(const Transform3D &, float, float, int, float, float, int, bool) {}
void NightfallXrRenderer::set_compositor_sharpening(int) {}
void NightfallXrRenderer::set_depth_sync(bool, int) {}
void NightfallXrRenderer::set_depth_refinement(bool, bool) {}
void NightfallXrRenderer::submit_frame(bool, uint32_t, uint32_t, uint32_t, PackedFloat32Array, float, float, bool, float, bool, bool, uint64_t, int, uint64_t, int, float, float, float, float, int) {}
void NightfallXrRenderer::upload_overlay(PackedByteArray, int, int) {}
void NightfallXrRenderer::set_overlay_source(int64_t, bool) {}
void NightfallXrRenderer::set_overlay_visible(bool) {}
void NightfallXrRenderer::set_overlay_message_height(int) {}
void NightfallXrRenderer::request_crop_sample() {}
PackedByteArray NightfallXrRenderer::consume_crop_sample() { return PackedByteArray(); }
void NightfallXrRenderer::request_ambient_sample() {}
PackedByteArray NightfallXrRenderer::consume_ambient_sample() { return PackedByteArray(); }
float NightfallXrRenderer::get_warp_gpu_ms() { return 0.0f; }
void NightfallXrRenderer::set_debug_solid_color(bool) {}
void NightfallXrRenderer::set_primary_crop(PackedFloat32Array) {}
void NightfallXrRenderer::set_screen_options(PackedFloat32Array, Color) {}
void NightfallXrRenderer::set_crt_mode(int) {}
void NightfallXrRenderer::set_secondary_screens(Array) {}
int NightfallXrRenderer::get_secondary_screen_count() const { return 0; }
#endif

void NightfallXrRenderer::clear_reference_space_changes() {
	std::lock_guard<std::mutex> lock(reference_change_mutex);
	reference_changes.clear();
}
