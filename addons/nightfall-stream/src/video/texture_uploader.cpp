#include "texture_uploader.h"
#include "yuv_shader.h"
#include <godot_cpp/variant/utility_functions.hpp>
#include <cstring>

#include "nf_log.h"

#ifdef __ANDROID__
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl32.h>
#include <GLES2/gl2ext.h>
#include <android/native_window_jni.h>
#include <chrono>
#include <jni.h>
#include <poll.h>
#include <unistd.h>
#endif

using namespace godot;

static bool supports_android_hardware_buffer_import(RenderingDevice *rendering_device) {
#ifdef __ANDROID__
    if (!rendering_device || !rendering_device->has_method("texture_create_from_android_hardware_buffer")) {
        return false;
    }
    String rendering_method = RenderingServer::get_singleton()->get_current_rendering_method();
    return rendering_method != "gl_compatibility";
#else
    return rendering_device != nullptr;
#endif
}

TextureUploader::TextureUploader() {
    texture_mutex.instantiate();
    pending_native_width_ = 0;
    pending_native_height_ = 0;
}

TextureUploader::~TextureUploader() {
    cleanup();
}

void TextureUploader::set_active(bool nv12) {
    use_shader_conversion = true;
    is_nv12 = nv12;
}

void TextureUploader::set_texture_from_native_rid(RID p_tex_rid, int p_width, int p_height) {
    // Replaces the texture pipeline with a pre-existing GPU texture.
    // Used for zero-copy AHardwareBuffer import where the texture
    // is already on the GPU with YCbCr hardware conversion.
    use_shader_conversion = true;
    is_nv12 = false; // Single combined texture, not separate Y/UV planes

    RenderingServer *rs = RenderingServer::get_singleton();
    if (!rs) return;

    // Store pending state to avoid .bind(RID) issues with call_on_render_thread
    pending_native_rid_ = p_tex_rid;
    pending_native_width_ = p_width;
    pending_native_height_ = p_height;

    // Queue render thread setup to replace textures
    rs->call_on_render_thread(callable_mp(this, &TextureUploader::_render_thread_import_native_rt));
}

void TextureUploader::_render_thread_import_native(RID p_tex_rid, int p_width, int p_height) {
    // Original version with bound args - kept for reference
}

void TextureUploader::_render_thread_import_native_rt() {
    // Read pending state (avoids .bind(RID) issues with call_on_render_thread)
    RID p_tex_rid = pending_native_rid_;
    int p_width = pending_native_width_;
    int p_height = pending_native_height_;
    if (!p_tex_rid.is_valid()) return;

    std::lock_guard<godot::Mutex> lock(*(texture_mutex.ptr()));

    RenderingServer *rs = RenderingServer::get_singleton();
    rd = rs ? rs->get_rendering_device() : nullptr;
    if (!supports_android_hardware_buffer_import(rd)) {
        rd = nullptr;
    }

    if (!rd) return;

    // Retire the previous frame's texture into the delayed-free queue instead of
    // freeing it immediately (see NATIVE_TEX_FREE_DELAY_FRAMES comment in the header).
    // Indices 1/2 are unused by this path (leftover slots shared with the 3-plane
    // software YUV path) and are never populated here, so nothing to retire for them.
    if (rd_texture_rid[0].is_valid() && rd_texture_rid[0] != p_tex_rid) {
        pending_native_tex_free_.push_back({ rd_texture_rid[0], rs_texture_rid[0] });
    } else if (rs_texture_rid[0].is_valid()) {
        // rd_texture_rid[0] happened to match the new RID (shouldn't normally happen)
        // but we still hold a separate rs_texture_rid wrapper around it - retire that.
        pending_native_tex_free_.push_back({ RID(), rs_texture_rid[0] });
    }
    rd_texture_wrappers[0].unref();
    rd_texture_rid[0] = RID();
    rs_texture_rid[0] = RID();
    while ((int)pending_native_tex_free_.size() > NATIVE_TEX_FREE_DELAY_FRAMES) {
        PendingNativeTexFree oldest = pending_native_tex_free_.front();
        pending_native_tex_free_.pop_front();
        if (oldest.rs_tex.is_valid()) rs->free_rid(oldest.rs_tex);
        if (oldest.rd_tex.is_valid()) rd->free_rid(oldest.rd_tex);
    }

    // Use the imported texture directly
    rd_texture_rid[0] = p_tex_rid;
    rs_texture_rid[0] = rs->texture_rd_create(p_tex_rid);
#ifdef __ANDROID__
    __android_log_print(ANDROID_LOG_INFO, "STRDEBG", "import_native_rt: rs_tex valid=%d",
        (int)rs_texture_rid[0].is_valid());
#endif

    if (rd_texture_wrappers[0].is_null())
        rd_texture_wrappers[0].instantiate();
    rd_texture_wrappers[0]->set_texture_rd_rid(p_tex_rid);

    ensure_shader_material();
    if (shader_material.is_valid()) {
        shader_material->set_shader_parameter("tex_y", rd_texture_wrappers[0]);
        shader_material->set_shader_parameter("is_semi_planar", false);
        shader_material->set_shader_parameter("is_nv12_rd", false);
        shader_material->set_shader_parameter("color_matrix_type", 3);
        shader_material->set_shader_parameter("color_range", 1);
        shader_material->set_shader_parameter("swap_uv", false);
    }

    new_frame_available_.store(true);
#ifdef __ANDROID__
    __android_log_print(ANDROID_LOG_INFO, "STRDEBG", "import_native_rt: complete");
#endif

    current_width = p_width;
    current_height = p_height;

    // Clear pending state
    pending_native_rid_ = RID();
}

void TextureUploader::ensure_shader_material() {
    if (shader_material.is_null()) {
        yuv_shader.instantiate();
        yuv_shader->set_code(YUV_SHADER_CODE);
        shader_material.instantiate();
        shader_material->set_shader(yuv_shader);
        shader_material->set_shader_parameter("is_semi_planar", false);
        shader_material->set_shader_parameter("is_nv12_rd", false);
        shader_material->set_shader_parameter("color_matrix_type", 3);
        shader_material->set_shader_parameter("color_range", 1);
        shader_material->set_shader_parameter("color_transfer_type", current_color_transfer_type_.load());
        shader_material->set_shader_parameter("swap_uv", false);
    }
}

void TextureUploader::setup(int width, int height, int format, int colorspace, int color_range, int color_transfer) {
    RenderingServer *rs = RenderingServer::get_singleton();
    if (rs) {
        rs->call_on_render_thread(callable_mp(this, &TextureUploader::_render_thread_setup).bind(width, height, format, colorspace, color_range, color_transfer));
    }
}

void TextureUploader::setup_bgra(int width, int height) {
    use_shader_conversion = true;
    is_nv12 = false;
    current_width = width;
    current_height = height;

    // Set shader params on main thread immediately so the ColorRect
    // (which shares this material) sees BGRA mode before first frame renders.
    if (shader_material.is_valid()) {
        shader_material->set_shader_parameter("is_semi_planar", false);
        shader_material->set_shader_parameter("is_nv12_rd", false);
        shader_material->set_shader_parameter("color_matrix_type", 3);
        shader_material->set_shader_parameter("color_range", 1);
        shader_material->set_shader_parameter("swap_uv", false);
    }

    RenderingServer *rs = RenderingServer::get_singleton();
    if (rs) {
        rs->call_on_render_thread(callable_mp(this, &TextureUploader::_render_thread_setup_bgra).bind(width, height));
    }
}

void TextureUploader::_render_thread_setup_bgra(int width, int height) {
    std::lock_guard<godot::Mutex> lock(*(texture_mutex.ptr()));

    RenderingServer *rs = RenderingServer::get_singleton();
    rd = rs ? rs->get_rendering_device() : nullptr;
    if (!supports_android_hardware_buffer_import(rd)) {
        rd = nullptr;
    }

    if (rd) {
        for (int i = 0; i < 3; i++) {
            rd_texture_wrappers[i].unref();
            if (rs_texture_rid[i].is_valid()) {
                rs->free_rid(rs_texture_rid[i]);
                rs_texture_rid[i] = RID();
            }
            if (rd_texture_rid[i].is_valid()) {
                rd->free_rid(rd_texture_rid[i]);
                rd_texture_rid[i] = RID();
            }
        }

        Ref<RDTextureFormat> tf;
        tf.instantiate();
        tf->set_width(width);
        tf->set_height(height);
        tf->set_depth(1);
        tf->set_array_layers(1);
        tf->set_format(RenderingDevice::DATA_FORMAT_R8G8B8A8_UNORM);
        tf->set_usage_bits(RenderingDevice::TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice::TEXTURE_USAGE_CAN_UPDATE_BIT | RenderingDevice::TEXTURE_USAGE_CAN_COPY_FROM_BIT);
        tf->set_texture_type(RenderingDevice::TEXTURE_TYPE_2D);

        Ref<RDTextureView> tv;
        tv.instantiate();

        PackedByteArray data;
        data.resize(width * height * 4);
        data.fill(0);

        TypedArray<PackedByteArray> data_array;
        data_array.push_back(data);

        rd_texture_rid[0] = rd->texture_create(tf, tv, data_array);
        rs_texture_rid[0] = rs->texture_rd_create(rd_texture_rid[0]);

        if (rd_texture_wrappers[0].is_null()) {
            rd_texture_wrappers[0].instantiate();
        }
        rd_texture_wrappers[0]->set_texture_rd_rid(rd_texture_rid[0]);
    } else {
        plane_images[0] = Image::create(width, height, false, Image::FORMAT_RGBA8);
        plane_images[0]->fill(Color(0, 0, 0, 1));
        plane_textures[0] = ImageTexture::create_from_image(plane_images[0]);
    }

    if (yuv_shader.is_null()) {
        yuv_shader.instantiate();
        yuv_shader->set_code(YUV_SHADER_CODE);
    }
    if (shader_material.is_null()) {
        shader_material.instantiate();
        shader_material->set_shader(yuv_shader);
    }

    if (shader_material.is_valid()) {
        shader_material->set_shader_parameter("is_semi_planar", false);
        shader_material->set_shader_parameter("is_nv12_rd", false);
        shader_material->set_shader_parameter("color_matrix_type", 3);
        shader_material->set_shader_parameter("color_range", 1);
        shader_material->set_shader_parameter("swap_uv", false);

        if (rd) {
            shader_material->set_shader_parameter("tex_y", rd_texture_wrappers[0]);
        } else {
            shader_material->set_shader_parameter("tex_y", plane_textures[0]);
        }
    }
}

void TextureUploader::_render_thread_setup(int width, int height, int format, int colorspace, int color_range, int color_transfer) {
    std::lock_guard<godot::Mutex> lock(*(texture_mutex.ptr()));
    AVPixelFormat av_format = (AVPixelFormat)format;
    AVColorSpace av_colorspace = (AVColorSpace)colorspace;
    AVColorRange av_color_range = (AVColorRange)color_range;
    current_color_transfer_type_.store(color_transfer);

    RenderingServer *rs = RenderingServer::get_singleton();
    if (rd) {
        for (int i = 0; i < 3; i++) {
            rd_texture_wrappers[i].unref();
            if (rs_texture_rid[i].is_valid()) {
                rs->free_rid(rs_texture_rid[i]);
                rs_texture_rid[i] = RID();
            }
            if (rd_texture_rid[i].is_valid()) {
                rd->free_rid(rd_texture_rid[i]);
                rd_texture_rid[i] = RID();
            }
        }
    }

    is_nv12 = (av_format == AV_PIX_FMT_NV12);
    bool is_yuv420p = (av_format == AV_PIX_FMT_YUV420P);

    if (!is_nv12 && !is_yuv420p) {
        if (av_format == AV_PIX_FMT_NONE) {
            is_nv12 = true;
        } else {
            use_shader_conversion = false;
            return;
        }
    }

    use_shader_conversion = true;
    current_width = width;
    current_height = height;

    int y_w = width;
    int y_h = height;
    int uv_w = width / 2;
    int uv_h = height / 2;

    rd = rs->get_rendering_device();
    if (!supports_android_hardware_buffer_import(rd)) {
        rd = nullptr;
    }
    if (rd) {
        auto create_rd_texture = [&](int idx, int w, int h, RenderingDevice::DataFormat fmt) {
            Ref<RDTextureFormat> tf;
            tf.instantiate();
            tf->set_width(w);
            tf->set_height(h);
            tf->set_depth(1);
            tf->set_array_layers(1);
            tf->set_format(fmt);
            tf->set_usage_bits(RenderingDevice::TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice::TEXTURE_USAGE_CAN_UPDATE_BIT | RenderingDevice::TEXTURE_USAGE_CAN_COPY_FROM_BIT);
            tf->set_texture_type(RenderingDevice::TEXTURE_TYPE_2D);

            Ref<RDTextureView> tv;
            tv.instantiate();

            PackedByteArray data;
            data.resize(w * h * (fmt == RenderingDevice::DATA_FORMAT_R8G8_UNORM ? 2 : 1));
            if (fmt == RenderingDevice::DATA_FORMAT_R8G8_UNORM || idx > 0)
                data.fill(128);
            else
                data.fill(0);

            TypedArray<PackedByteArray> data_array;
            data_array.push_back(data);

            rd_texture_rid[idx] = rd->texture_create(tf, tv, data_array);
            rs_texture_rid[idx] = rs->texture_rd_create(rd_texture_rid[idx]);

            if (rd_texture_wrappers[idx].is_null()) {
                rd_texture_wrappers[idx].instantiate();
            }
            rd_texture_wrappers[idx]->set_texture_rd_rid(rd_texture_rid[idx]);
        };

        create_rd_texture(0, y_w, y_h, RenderingDevice::DATA_FORMAT_R8_UNORM);
        create_rd_texture(1, is_nv12 ? y_w : uv_w, uv_h, RenderingDevice::DATA_FORMAT_R8_UNORM);
        create_rd_texture(2, uv_w, uv_h, RenderingDevice::DATA_FORMAT_R8_UNORM);
    } else {
        plane_images[0] = Image::create(y_w, y_h, false, Image::FORMAT_L8);
        plane_images[0]->fill(Color(0, 0, 0));
        plane_textures[0] = ImageTexture::create_from_image(plane_images[0]);

        plane_images[1] = Image::create(uv_w, uv_h, false, Image::FORMAT_L8);
        plane_images[1]->fill(Color(0.5, 0.5, 0.5));
        plane_textures[1] = ImageTexture::create_from_image(plane_images[1]);

        plane_images[2] = Image::create(uv_w, uv_h, false, Image::FORMAT_L8);
        plane_images[2]->fill(Color(0.5, 0.5, 0.5));
        plane_textures[2] = ImageTexture::create_from_image(plane_images[2]);
    }

    if (yuv_shader.is_null()) {
        yuv_shader.instantiate();
        yuv_shader->set_code(YUV_SHADER_CODE);
    }
    if (shader_material.is_null()) {
        shader_material.instantiate();
        shader_material->set_shader(yuv_shader);
    }

    int matrix_type = 1;
    if (av_colorspace == AVCOL_SPC_BT470BG || av_colorspace == AVCOL_SPC_SMPTE170M)
        matrix_type = 0;
    else if (av_colorspace == AVCOL_SPC_BT2020_NCL || av_colorspace == AVCOL_SPC_BT2020_CL)
        matrix_type = 2;
    else if (width < 1280 && height < 720)
        matrix_type = 0;

    int range_val = (av_color_range == AVCOL_RANGE_JPEG) ? 1 : 0;
    bool shader_semi = is_nv12 && !rd;

    if (shader_material.is_valid()) {
        shader_material->set_shader_parameter("is_semi_planar", shader_semi);
        shader_material->set_shader_parameter("is_nv12_rd", is_nv12 && rd);
        shader_material->set_shader_parameter("color_matrix_type", matrix_type);
        shader_material->set_shader_parameter("color_range", range_val);
        shader_material->set_shader_parameter("color_transfer_type", color_transfer);
        shader_material->set_shader_parameter("swap_uv", false);

        if (rd) {
            shader_material->set_shader_parameter("tex_y", rd_texture_wrappers[0]);
            shader_material->set_shader_parameter("tex_u", rd_texture_wrappers[1]);
            shader_material->set_shader_parameter("tex_v", rd_texture_wrappers[2]);
        } else {
            shader_material->set_shader_parameter("tex_y", plane_textures[0]);
            shader_material->set_shader_parameter("tex_u", plane_textures[1]);
            shader_material->set_shader_parameter("tex_v", plane_textures[2]);
        }
    }
}

void TextureUploader::update_colorspace(int colorspace, int color_range, int color_transfer) {
    AVColorSpace av_cs = (AVColorSpace)colorspace;
    AVColorRange av_cr = (AVColorRange)color_range;

    int matrix_type = 1;
    if (av_cs == AVCOL_SPC_BT470BG || av_cs == AVCOL_SPC_SMPTE170M)
        matrix_type = 0;
    else if (av_cs == AVCOL_SPC_BT2020_NCL || av_cs == AVCOL_SPC_BT2020_CL)
        matrix_type = 2;

    int range_val = (av_cr == AVCOL_RANGE_JPEG) ? 1 : 0;

    current_color_transfer_type_.store(color_transfer);
    if (shader_material.is_valid()) {
        shader_material->set_shader_parameter("color_matrix_type", matrix_type);
        shader_material->set_shader_parameter("color_range", range_val);
    }
    RenderingServer *rs = RenderingServer::get_singleton();
    if (rs) {
        rs->call_on_render_thread(callable_mp(this, &TextureUploader::_render_thread_apply_color_transfer));
    }
}

void TextureUploader::update_color_transfer(int color_transfer) {
    current_color_transfer_type_.store(color_transfer);
    RenderingServer *rs = RenderingServer::get_singleton();
    if (rs) {
        rs->call_on_render_thread(callable_mp(this, &TextureUploader::_render_thread_apply_color_transfer));
    }
}

void TextureUploader::_render_thread_apply_color_transfer() {
    ensure_shader_material();
    if (shader_material.is_valid()) {
        shader_material->set_shader_parameter("color_transfer_type", current_color_transfer_type_.load());
    }
}

void TextureUploader::update_from_frame(AVFrame *frame) {
    if (!frame || !use_shader_conversion) return;

    static int upload_count = 0;
    upload_count++;
    if (upload_count <= 3 || upload_count % 60 == 0) {
        NF_LOG("TextureUploader", "Update #%d: %dx%d fmt=%d(%s) nv12=%d linesize=%d,%d,%d",
               upload_count, frame->width, frame->height, frame->format,
               av_get_pix_fmt_name((AVPixelFormat)frame->format),
               is_nv12, frame->linesize[0], frame->linesize[1], frame->linesize[2]);
    }

    RenderingServer *rs = RenderingServer::get_singleton();

    if (rd) {
        std::lock_guard<godot::Mutex> lock(*(texture_mutex.ptr()));

        auto upload_rd = [&](int idx, int av_idx, int w, int h, int bpp) {
            int src_stride = frame->linesize[av_idx];
            int dst_stride = w * bpp;
            int required_size = dst_stride * h;

            if (rd_texture_buffers[idx].size() != required_size)
                rd_texture_buffers[idx].resize(required_size);

            uint8_t *dst = rd_texture_buffers[idx].ptrw();
            uint8_t *src = frame->data[av_idx];

            if (src_stride == dst_stride) {
                memcpy(dst, src, required_size);
            } else {
                for (int i = 0; i < h; i++)
                    memcpy(dst + i * dst_stride, src + i * src_stride, dst_stride);
            }
        };

        upload_rd(0, 0, frame->width, frame->height, 1);

        if (is_nv12) {
            upload_rd(1, 1, frame->width, frame->height / 2, 1);
        } else {
            upload_rd(1, 1, frame->width / 2, frame->height / 2, 1);
            upload_rd(2, 2, frame->width / 2, frame->height / 2, 1);
        }

        pending_gpu_update.store(true);
    }

    if (rd) {
        rs->call_on_render_thread(callable_mp(this, &TextureUploader::perform_gpu_update));
        return;
    }

    auto upload_plane = [&](int gl_idx, int av_idx, int w, int h, int bpp) {
        Ref<Image> img = plane_images[gl_idx];
        Ref<ImageTexture> tex = plane_textures[gl_idx];
        if (img.is_null() || img->is_empty() || tex.is_null()) return;

        int src_stride = frame->linesize[av_idx];
        int dst_stride = w * bpp;
        int required_size = dst_stride * h;

        if (plane_buffers[gl_idx].size() != required_size)
            plane_buffers[gl_idx].resize(required_size);

        uint8_t *dst = plane_buffers[gl_idx].ptrw();
        uint8_t *src = frame->data[av_idx];

        if (src_stride == dst_stride) {
            memcpy(dst, src, required_size);
        } else {
            for (int i = 0; i < h; i++)
                memcpy(dst + i * dst_stride, src + i * src_stride, dst_stride);
        }

        static int plane_log_count[3] = {0, 0, 0};
        if (plane_log_count[gl_idx] < 5) {
            plane_log_count[gl_idx]++;
            int mn = 255, mx = 0;
            long sum = 0;
            for (int i = 0; i < required_size; i++) {
                uint8_t b = dst[i];
                if (b < mn) mn = b;
                if (b > mx) mx = b;
                sum += b;
            }
            NF_LOG("TextureUploader", "upload_plane gl_idx=%d %dx%d bpp=%d stride=%d/%d min=%d max=%d mean=%ld",
                   gl_idx, w, h, bpp, src_stride, dst_stride, mn, mx, sum / required_size);
        }

        img->set_data(w, h, false, (bpp == 2) ? Image::FORMAT_RG8 : Image::FORMAT_L8, plane_buffers[gl_idx]);
        if (img->is_empty()) return;
        tex->update(img);
    };

    upload_plane(0, 0, frame->width, frame->height, 1);
    if (is_nv12) {
        upload_plane(1, 1, frame->width / 2, frame->height / 2, 2);
    } else {
        upload_plane(1, 1, frame->width / 2, frame->height / 2, 1);
        upload_plane(2, 2, frame->width / 2, frame->height / 2, 1);
    }
}

void TextureUploader::update_from_raw_nv12(int width, int height, const uint8_t *data, uint32_t y_size, uint32_t uv_size) {
    if (!data || !use_shader_conversion) return;

    const uint8_t *y_data = data;
    const uint8_t *uv_data = data + y_size;

    RenderingServer *rs = RenderingServer::get_singleton();

    if (rd) {
        std::lock_guard<godot::Mutex> lock(*(texture_mutex.ptr()));

        int y_stride = width;
        int required_y = y_stride * height;
        if (rd_texture_buffers[0].size() != required_y)
            rd_texture_buffers[0].resize(required_y);
        memcpy(rd_texture_buffers[0].ptrw(), y_data, required_y);

        if (is_nv12) {
            int uv_stride = width;
            int required_uv = uv_stride * (height / 2);
            if (rd_texture_buffers[1].size() != required_uv)
                rd_texture_buffers[1].resize(required_uv);
            memcpy(rd_texture_buffers[1].ptrw(), uv_data, required_uv);
        } else {
            int uv_w = width / 2;
            int uv_h = height / 2;
            int required_u = uv_w * uv_h;
            int required_v = uv_w * uv_h;
            if (rd_texture_buffers[1].size() != required_u)
                rd_texture_buffers[1].resize(required_u);
            if (rd_texture_buffers[2].size() != required_v)
                rd_texture_buffers[2].resize(required_v);
            uint8_t *u_dst = rd_texture_buffers[1].ptrw();
            uint8_t *v_dst = rd_texture_buffers[2].ptrw();
            for (int i = 0; i < uv_w * uv_h; i++) {
                u_dst[i] = uv_data[i * 2];
                v_dst[i] = uv_data[i * 2 + 1];
            }
        }

        pending_gpu_update.store(true);
        rs->call_on_render_thread(callable_mp(this, &TextureUploader::perform_gpu_update));
        return;
    }

    int y_stride = width;
    if (plane_buffers[0].size() != (int)y_size)
        plane_buffers[0].resize(y_size);
    memcpy(plane_buffers[0].ptrw(), y_data, y_size);
    plane_images[0]->set_data(width, height, false, Image::FORMAT_L8, plane_buffers[0]);
    rs->texture_2d_update(plane_textures[0]->get_rid(), plane_images[0], 0);

    if (is_nv12) {
        int uv_h = height / 2;
        PackedByteArray uv_buf;
        uv_buf.resize(uv_size);
        memcpy(uv_buf.ptrw(), uv_data, uv_size);
        plane_images[1]->set_data(width / 2, uv_h, false, Image::FORMAT_RG8, uv_buf);
        rs->texture_2d_update(plane_textures[1]->get_rid(), plane_images[1], 0);
    } else {
        int uv_w = width / 2;
        int uv_h = height / 2;
        PackedByteArray u_buf, v_buf;
        u_buf.resize(uv_w * uv_h);
        v_buf.resize(uv_w * uv_h);
        for (int i = 0; i < uv_w * uv_h; i++) {
            u_buf.ptrw()[i] = uv_data[i * 2];
            v_buf.ptrw()[i] = uv_data[i * 2 + 1];
        }
        plane_images[1]->set_data(uv_w, uv_h, false, Image::FORMAT_L8, u_buf);
        rs->texture_2d_update(plane_textures[1]->get_rid(), plane_images[1], 0);
        plane_images[2]->set_data(uv_w, uv_h, false, Image::FORMAT_L8, v_buf);
        rs->texture_2d_update(plane_textures[2]->get_rid(), plane_images[2], 0);
    }
}

void TextureUploader::update_from_raw_bgra(int width, int height, const uint8_t *data, uint32_t data_size) {
    if (!data || !use_shader_conversion) return;

    RenderingServer *rs = RenderingServer::get_singleton();

    if (rd) {
        std::lock_guard<godot::Mutex> lock(*(texture_mutex.ptr()));

        int required = width * height * 4;
        if (rd_texture_buffers[0].size() != required)
            rd_texture_buffers[0].resize(required);

        int src_stride = width * 4;
        int dst_stride = width * 4;
        if (src_stride == dst_stride) {
            memcpy(rd_texture_buffers[0].ptrw(), data, required);
        } else {
            uint8_t *dst = rd_texture_buffers[0].ptrw();
            for (int i = 0; i < height; i++)
                memcpy(dst + i * dst_stride, data + i * src_stride, dst_stride);
        }

        pending_gpu_update.store(true);
        rs->call_on_render_thread(callable_mp(this, &TextureUploader::perform_gpu_update));
        return;
    }

    PackedByteArray bgra_buf;
    bgra_buf.resize(data_size);
    memcpy(bgra_buf.ptrw(), data, data_size);
    Ref<Image> img = Image::create_from_data(width, height, false, Image::FORMAT_RGBA8, bgra_buf);
    if (img.is_valid() && !img->is_empty() && plane_textures[0].is_valid()) {
        rs->texture_2d_update(plane_textures[0]->get_rid(), img, 0);
    }
}

#ifdef __ANDROID__
extern JavaVM *nightfall_get_jvm();
extern jclass nightfall_get_godot_app_class();

namespace {
const char *GLES_EXTERNAL_VERTEX_SHADER = R"(
#version 300 es
uniform mat4 u_tex_matrix;
out vec2 v_uv;
void main() {
    vec2 position;
    vec2 uv;
    if (gl_VertexID == 0) {
        position = vec2(-1.0, -1.0); uv = vec2(0.0, 0.0);
    } else if (gl_VertexID == 1) {
        position = vec2(1.0, -1.0); uv = vec2(1.0, 0.0);
    } else if (gl_VertexID == 2) {
        position = vec2(-1.0, 1.0); uv = vec2(0.0, 1.0);
    } else {
        position = vec2(1.0, 1.0); uv = vec2(1.0, 1.0);
    }
    gl_Position = vec4(position, 0.0, 1.0);
    uv.y = 1.0 - uv.y;
    v_uv = (u_tex_matrix * vec4(uv, 0.0, 1.0)).xy;
}
)";

const char *GLES_EXTERNAL_FRAGMENT_SHADER = R"(
#version 300 es
#extension GL_OES_EGL_image_external_essl3 : require
precision mediump float;
uniform samplerExternalOES u_video;
in vec2 v_uv;
out vec4 frag_color;
void main() {
    frag_color = texture(u_video, v_uv);
}
)";

// The full-resolution display copy above should remain a single sample. Depth
// capture is a very different operation: reducing a desktop frame to the
// model's 384x384 input without a real minification filter aliases text and
// other sub-model-pixel detail according to its position on the sampling grid.
// Match depth_downscale.gdshader's established 4x4 footprint average on the
// asynchronous native path. Each tap is still bilinear-filtered by the OES
// sampler, and this shader runs only for requested model-input captures.
const char *GLES_DEPTH_CAPTURE_FRAGMENT_SHADER = R"(
#version 300 es
#extension GL_OES_EGL_image_external_essl3 : require
precision highp float;
uniform samplerExternalOES u_video;
in vec2 v_uv;
out vec4 frag_color;
const int TAPS = 4;
void main() {
    vec2 footprint = fwidth(v_uv);
    vec2 tap_step = footprint / float(TAPS);
    vec3 sum = vec3(0.0);
    for (int y = 0; y < TAPS; ++y) {
        for (int x = 0; x < TAPS; ++x) {
            vec2 offset = tap_step * (vec2(float(x), float(y)) + 0.5)
                    - footprint * 0.5;
            sum += texture(u_video, clamp(v_uv + offset, 0.0, 1.0)).rgb;
        }
    }
    frag_color = vec4(sum / float(TAPS * TAPS), 1.0);
}
)";

GLuint compile_gles_shader(GLenum type, const char *source) {
    GLuint shader = glCreateShader(type);
    glShaderSource(shader, 1, &source, nullptr);
    glCompileShader(shader);
    GLint compiled = GL_FALSE;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &compiled);
    if (compiled == GL_TRUE) return shader;
    char log[512]{};
    glGetShaderInfoLog(shader, sizeof(log), nullptr, log);
    NF_LOGE("TextureUploader", "GLES shader compile failed: %s", log);
    glDeleteShader(shader);
    return 0;
}

JNIEnv *get_gles_jni_env(JavaVM *&out_vm) {
    out_vm = nightfall_get_jvm();
    if (!out_vm) return nullptr;
    JNIEnv *env = nullptr;
    const jint status = out_vm->GetEnv(reinterpret_cast<void **>(&env), JNI_VERSION_1_6);
    if (status == JNI_EDETACHED) {
        if (out_vm->AttachCurrentThread(&env, nullptr) != JNI_OK) return nullptr;
    } else if (status != JNI_OK) {
        return nullptr;
    }
    return env;
}

// Browser polling can run inside Godot's canvas draw frame rather than at the
// decoder's usual dispatch boundary. Preserve actual driver state so our raw GL
// operations neither inherit clipping/samplers nor invalidate Godot's cache.
class BrowserGlState {
    bool enabled_;
    GLint active_ = 0, active_oes_ = 0, active_tex2d_ = 0, oes_ = 0, tex2d_ = 0, sampler_ = 0;
    GLint draw_fbo_ = 0, read_fbo_ = 0, program_ = 0, viewport_[4]{};
    GLboolean color_mask_[4]{};
    static constexpr GLenum capabilities_[7] = {
        GL_SCISSOR_TEST, GL_DEPTH_TEST, GL_STENCIL_TEST, GL_BLEND,
        GL_CULL_FACE, GL_RASTERIZER_DISCARD, GL_SAMPLE_ALPHA_TO_COVERAGE
    };
    GLboolean capabilities_enabled_[7]{};
public:
    explicit BrowserGlState(bool enabled) : enabled_(enabled) {
        if (!enabled_) return;
        glGetIntegerv(GL_ACTIVE_TEXTURE, &active_);
        glGetIntegerv(GL_TEXTURE_BINDING_EXTERNAL_OES, &active_oes_);
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &active_tex2d_);
        glActiveTexture(GL_TEXTURE0);
        glGetIntegerv(GL_TEXTURE_BINDING_EXTERNAL_OES, &oes_);
        glGetIntegerv(GL_TEXTURE_BINDING_2D, &tex2d_);
        glGetIntegerv(GL_SAMPLER_BINDING, &sampler_);
        glActiveTexture(active_);
        glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &draw_fbo_);
        glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &read_fbo_);
        glGetIntegerv(GL_CURRENT_PROGRAM, &program_);
        glGetIntegerv(GL_VIEWPORT, viewport_);
        glGetBooleanv(GL_COLOR_WRITEMASK, color_mask_);
        for (int i = 0; i < 7; ++i) capabilities_enabled_[i] = glIsEnabled(capabilities_[i]);
    }
    void prepare_copy() {
        if (!enabled_) return;
        for (GLenum capability : capabilities_) glDisable(capability);
        glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);
        glBindSampler(0, 0); // OES texture's own non-mipmapped linear sampler.
    }
    ~BrowserGlState() {
        if (!enabled_) return;
        glUseProgram(program_);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, draw_fbo_);
        glBindFramebuffer(GL_READ_FRAMEBUFFER, read_fbo_);
        glViewport(viewport_[0], viewport_[1], viewport_[2], viewport_[3]);
        glColorMask(color_mask_[0], color_mask_[1], color_mask_[2], color_mask_[3]);
        for (int i = 0; i < 7; ++i) {
            if (capabilities_enabled_[i]) glEnable(capabilities_[i]); else glDisable(capabilities_[i]);
        }
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_EXTERNAL_OES, oes_);
        glBindTexture(GL_TEXTURE_2D, tex2d_);
        glBindSampler(0, sampler_);
        glActiveTexture(active_);
        glBindTexture(GL_TEXTURE_EXTERNAL_OES, active_oes_);
        glBindTexture(GL_TEXTURE_2D, active_tex2d_);
    }
};
} // namespace

void TextureUploader::_render_thread_open_browser() {
    if (!browser_requested_.load()) return;
    BrowserGlState browser_state(true);
    browser_probe_frames_ = 0;
    // Every browser session gets a fresh SurfaceTexture and BufferQueue, as
    // decoder reconnects do. A reused one never delivered a frame to the next
    // session's virtual display, so a second browser timed out.
    _render_thread_create_android_gles_surface();
    if (!browser_requested_.load() || !gles_surface_ready_) return;
    JavaVM *vm = nullptr;
    JNIEnv *env = get_gles_jni_env(vm);
    jclass app = nightfall_get_godot_app_class();
    if (!env || !app) return;
    jmethodID method = env->GetStaticMethodID(app, "openBrowserFor", "(ILandroid/view/Surface;Landroid/graphics/SurfaceTexture;II)V");
    jobject surface = ANativeWindow_toSurface(env, gles_decoder_window_);
    if (method && surface) env->CallStaticVoidMethod(app, method, browser_id_, surface,
            static_cast<jobject>(gles_surface_texture_java_), gles_surface_width_, gles_surface_height_);
    if (surface) env->DeleteLocalRef(surface);
    if (env->ExceptionCheck()) {
        env->ExceptionClear();
        NF_LOGE("BrowserPrototype", "Could not open Java GPU browser");
    }
    browser_open_dispatched_.store(true);
    if (!browser_requested_.load()) close_browser_prototype();
}

void TextureUploader::_render_thread_resize_browser(int width, int height) {
    if (!browser_requested_.load() || !gles_surface_ready_ || !gles_output_texture_ || plane_textures[0].is_null()) return;
    JavaVM *vm = nullptr;
    JNIEnv *env = get_gles_jni_env(vm);
    jclass app = nightfall_get_godot_app_class();
    jmethodID resize = env && app ? env->GetStaticMethodID(app, "resizeBrowserFor", "(III)V") : nullptr;
    if (!resize) { if (env && env->ExceptionCheck()) env->ExceptionClear(); return; }
    BrowserGlState browser_state(true);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, gles_output_texture_);
    // Retain the texture name/RID: consumers were drained by ScreenSources,
    // and no old native handle can be deleted or rebound behind Godot's cache.
    glGetError(); // Attribute the following error check to this allocation.
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, width, height, 0, GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
    if (glGetError() != GL_NO_ERROR) { NF_LOGE("BrowserPrototype", "Browser output resize failed"); return; }
    plane_textures[0]->set_size_override(Vector2i(width, height));
    current_width = width;
    current_height = height;
    {
        std::lock_guard<std::mutex> lock(gles_surface_mutex_);
        gles_surface_width_ = width;
        gles_surface_height_ = height;
    }
    new_frame_available_.store(false);
    env->CallStaticVoidMethod(app, resize, browser_id_, width, height);
    if (env->ExceptionCheck()) { env->ExceptionClear(); NF_LOGE("BrowserPrototype", "Java browser resize failed"); }
}

ANativeWindow *TextureUploader::create_android_gles_decoder_surface(int width, int height) {
    RenderingServer *rs = RenderingServer::get_singleton();
    if (!rs) return nullptr;
    {
        std::lock_guard<std::mutex> lock(gles_surface_mutex_);
        // Never reuse a window from the decoder thread: cleanup of the previous
        // connection may still be queued on the render thread. Returning it here
        // would let MediaCodec attach to a surface that cleanup then abandons.
        gles_surface_width_ = width;
        gles_surface_height_ = height;
        gles_surface_ready_ = false;
        gles_surface_failed_ = false;
    }
    rs->call_on_render_thread(callable_mp(this, &TextureUploader::_render_thread_create_android_gles_surface));
    std::unique_lock<std::mutex> lock(gles_surface_mutex_);
    if (!gles_surface_cv_.wait_for(lock, std::chrono::seconds(5), [this] {
            return gles_surface_ready_ || gles_surface_failed_;
        })) {
        NF_LOGE("TextureUploader", "Timed out creating GLES decoder SurfaceTexture");
        return nullptr;
    }
    return gles_surface_ready_ ? gles_decoder_window_ : nullptr;
}

void TextureUploader::_render_thread_create_android_gles_surface() {
    const int width = gles_surface_width_;
    const int height = gles_surface_height_;
    // Creation runs after previously queued cleanup. Also retire any remaining
    // surface here so every decoder connection owns a fresh BufferQueue.
    _render_thread_destroy_android_gles_surface();
    auto fail = [this] {
        std::lock_guard<std::mutex> lock(gles_surface_mutex_);
        gles_surface_failed_ = true;
        gles_surface_cv_.notify_all();
    };

    if (gles_decoder_window_ || width <= 0 || height <= 0) {
        NF_LOGE("TextureUploader", "GLES decoder surface requested with invalid state");
        fail();
        return;
    }

    JavaVM *vm = nullptr;
    JNIEnv *env = get_gles_jni_env(vm);
    if (!env) {
        NF_LOGE("TextureUploader", "Unable to get JNIEnv on Godot GLES render thread");
        fail();
        return;
    }

    GLuint vertex = compile_gles_shader(GL_VERTEX_SHADER, GLES_EXTERNAL_VERTEX_SHADER);
    GLuint fragment = compile_gles_shader(GL_FRAGMENT_SHADER, GLES_EXTERNAL_FRAGMENT_SHADER);
    GLuint depth_fragment = compile_gles_shader(GL_FRAGMENT_SHADER, GLES_DEPTH_CAPTURE_FRAGMENT_SHADER);
    if (!vertex || !fragment || !depth_fragment) {
        if (vertex) glDeleteShader(vertex);
        if (fragment) glDeleteShader(fragment);
        if (depth_fragment) glDeleteShader(depth_fragment);
        fail();
        return;
    }
    gles_blit_program_ = glCreateProgram();
    glAttachShader(gles_blit_program_, vertex);
    glAttachShader(gles_blit_program_, fragment);
    glLinkProgram(gles_blit_program_);
    GLint linked = GL_FALSE;
    glGetProgramiv(gles_blit_program_, GL_LINK_STATUS, &linked);
    if (linked != GL_TRUE) {
        char log[512]{};
        glGetProgramInfoLog(gles_blit_program_, sizeof(log), nullptr, log);
        NF_LOGE("TextureUploader", "GLES external blit link failed: %s", log);
        glDeleteProgram(gles_blit_program_);
        gles_blit_program_ = 0;
        glDeleteShader(vertex);
        glDeleteShader(fragment);
        glDeleteShader(depth_fragment);
        fail();
        return;
    }

    gles_depth_program_ = glCreateProgram();
    glAttachShader(gles_depth_program_, vertex);
    glAttachShader(gles_depth_program_, depth_fragment);
    glLinkProgram(gles_depth_program_);
    glDeleteShader(vertex);
    glDeleteShader(fragment);
    glDeleteShader(depth_fragment);
    linked = GL_FALSE;
    glGetProgramiv(gles_depth_program_, GL_LINK_STATUS, &linked);
    if (linked != GL_TRUE) {
        char log[512]{};
        glGetProgramInfoLog(gles_depth_program_, sizeof(log), nullptr, log);
        NF_LOGE("TextureUploader", "GLES depth capture link failed: %s", log);
        glDeleteProgram(gles_depth_program_);
        glDeleteProgram(gles_blit_program_);
        gles_depth_program_ = 0;
        gles_blit_program_ = 0;
        fail();
        return;
    }

    glGenTextures(1, &gles_oes_texture_);
    glBindTexture(GL_TEXTURE_EXTERNAL_OES, gles_oes_texture_);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);

    jclass surface_texture_class = env->FindClass("android/graphics/SurfaceTexture");
    jmethodID constructor = surface_texture_class ? env->GetMethodID(surface_texture_class, "<init>", "(I)V") : nullptr;
    jmethodID set_size = surface_texture_class ? env->GetMethodID(surface_texture_class, "setDefaultBufferSize", "(II)V") : nullptr;
    jmethodID update_method = surface_texture_class ? env->GetMethodID(surface_texture_class, "updateTexImage", "()V") : nullptr;
    jmethodID timestamp_method = surface_texture_class ? env->GetMethodID(surface_texture_class, "getTimestamp", "()J") : nullptr;
    jmethodID transform_method = surface_texture_class ? env->GetMethodID(surface_texture_class, "getTransformMatrix", "([F)V") : nullptr;
    jmethodID release_method = surface_texture_class ? env->GetMethodID(surface_texture_class, "release", "()V") : nullptr;
    if (!surface_texture_class || !constructor || !set_size || !update_method || !transform_method || !release_method) {
        NF_LOGE("TextureUploader", "SurfaceTexture JNI methods unavailable");
        if (env->ExceptionCheck()) env->ExceptionClear();
        fail();
        return;
    }
    jobject local_surface_texture = env->NewObject(surface_texture_class, constructor, (jint)gles_oes_texture_);
    if (!local_surface_texture || env->ExceptionCheck()) {
        if (env->ExceptionCheck()) env->ExceptionClear();
        NF_LOGE("TextureUploader", "SurfaceTexture construction failed");
        fail();
        return;
    }
    env->CallVoidMethod(local_surface_texture, set_size, width, height);
    if (env->ExceptionCheck()) {
        env->ExceptionClear();
        NF_LOGE("TextureUploader", "SurfaceTexture setDefaultBufferSize failed");
        env->DeleteLocalRef(local_surface_texture);
        fail();
        return;
    }
    jclass surface_class = env->FindClass("android/view/Surface");
    jmethodID surface_constructor = surface_class
        ? env->GetMethodID(surface_class, "<init>", "(Landroid/graphics/SurfaceTexture;)V") : nullptr;
    jobject local_surface = surface_constructor
        ? env->NewObject(surface_class, surface_constructor, local_surface_texture) : nullptr;
    if (!local_surface || env->ExceptionCheck()) {
        if (env->ExceptionCheck()) env->ExceptionClear();
        NF_LOGE("TextureUploader", "Surface construction failed");
        env->DeleteLocalRef(local_surface_texture);
        fail();
        return;
    }
    gles_decoder_window_ = ANativeWindow_fromSurface(env, local_surface);
    NF_LOG("TextureUploader", "Created GLES decoder surface %p (%dx%d)",
        static_cast<void *>(gles_decoder_window_), width, height);
    env->DeleteLocalRef(local_surface);
    gles_surface_texture_java_ = env->NewGlobalRef(local_surface_texture);
    jfloatArray local_matrix = env->NewFloatArray(16);
    gles_transform_matrix_java_ = local_matrix ? env->NewGlobalRef(local_matrix) : nullptr;
    if (local_matrix) env->DeleteLocalRef(local_matrix);
    gles_update_method_ = reinterpret_cast<void *>(update_method);
    gles_timestamp_method_ = reinterpret_cast<void *>(timestamp_method);
    gles_transform_method_ = reinterpret_cast<void *>(transform_method);
    gles_release_method_ = reinterpret_cast<void *>(release_method);
    env->DeleteLocalRef(local_surface_texture);
    env->DeleteLocalRef(surface_texture_class);
    if (!gles_surface_texture_java_ || !gles_transform_matrix_java_) {
        NF_LOGE("TextureUploader", "Failed to cache GLES SurfaceTexture JNI state");
        fail();
        return;
    }
    if (!gles_decoder_window_) {
        NF_LOGE("TextureUploader", "ANativeWindow_fromSurface failed");
        fail();
        return;
    }

    glGenTextures(1, &gles_output_texture_);
    glBindTexture(GL_TEXTURE_2D, gles_output_texture_);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, width, height, 0, GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
    glGenFramebuffers(1, &gles_fbo_);
    gles_video_uniform_ = glGetUniformLocation(gles_blit_program_, "u_video");
    gles_matrix_uniform_ = glGetUniformLocation(gles_blit_program_, "u_tex_matrix");
    gles_depth_video_uniform_ = glGetUniformLocation(gles_depth_program_, "u_video");
    gles_depth_matrix_uniform_ = glGetUniformLocation(gles_depth_program_, "u_tex_matrix");

    RenderingServer *rs = RenderingServer::get_singleton();
    PackedByteArray placeholder_data;
    placeholder_data.resize(width * height * 4);
    placeholder_data.fill(0);
    Ref<Image> placeholder = Image::create_from_data(width, height, false, Image::FORMAT_RGBA8, placeholder_data);
    plane_textures[0] = ImageTexture::create_from_image(placeholder);
    RID native_texture = rs->texture_create_from_native_handle(
        RenderingServer::TEXTURE_TYPE_2D, Image::FORMAT_RGBA8,
        (uint64_t)gles_output_texture_, width, height, 1);
    if (!native_texture.is_valid() || plane_textures[0].is_null()) {
        NF_LOGE("TextureUploader", "Godot refused GLES native output texture");
        fail();
        return;
    }
    rs->texture_replace(plane_textures[0]->get_rid(), native_texture);
    use_shader_conversion = true;
    is_nv12 = false;
    current_width = width;
    current_height = height;
    ensure_shader_material();
    shader_material->set_shader_parameter("tex_y", plane_textures[0]);
    shader_material->set_shader_parameter("is_semi_planar", false);
    shader_material->set_shader_parameter("is_nv12_rd", false);
    shader_material->set_shader_parameter("color_matrix_type", 3);
    shader_material->set_shader_parameter("color_range", 1);
    shader_material->set_shader_parameter("swap_uv", false);

    NF_LOG("TextureUploader", "GLES external decoder surface ready: %dx%d", width, height);
    {
        std::lock_guard<std::mutex> lock(gles_surface_mutex_);
        gles_surface_ready_ = true;
        gles_surface_owner_context_ = reinterpret_cast<void *>(eglGetCurrentContext());
        gles_surface_cv_.notify_all();
    }
}

void TextureUploader::update_android_gles_external_texture() {
    RenderingServer *rs = RenderingServer::get_singleton();
    if (!rs) return;
    std::unique_lock<std::mutex> lock(gles_surface_mutex_);
    if (xr_owned_latch_.load()) return;
    if(frame_paced_gles_.load()) {
        if(gles_surface_ready_) frame_paced_pending_.store(true);
        return;
    }
    ++gles_decode_call_count_;
    if (!gles_surface_ready_ || gles_update_queued_) {
        if (gles_surface_ready_) ++gles_decode_coalesced_count_;
        if (gles_decode_call_count_ >= 120) {
            NF_LOG("TextureUploader", "Decode-thread GLES request rate: %d calls, %d coalesced (render thread busy)",
                    gles_decode_call_count_, gles_decode_coalesced_count_);
            gles_decode_call_count_ = 0;
            gles_decode_coalesced_count_ = 0;
        }
        return;
    }
    gles_update_queued_ = true;
    static std::atomic<int> queued_updates{0};
    const int queued_update = ++queued_updates;
    if (queued_update <= 3) {
        NF_LOG("TextureUploader", "Queued GLES external frame #%d", queued_update);
    }
    if (gles_decode_call_count_ >= 120) {
        NF_LOG("TextureUploader", "Decode-thread GLES request rate: %d calls, %d coalesced (render thread busy)",
                gles_decode_call_count_, gles_decode_coalesced_count_);
        gles_decode_call_count_ = 0;
        gles_decode_coalesced_count_ = 0;
    }
    // Decoder workers queue this callback, but browser polling runs on Godot's
    // main/render thread in the default thread-safe renderer. In that case
    // call_on_render_thread executes inline and the callback takes this same
    // mutex. Never dispatch while holding it, even for an apparent "queue" API.
    lock.unlock();
    rs->call_on_render_thread(callable_mp(this, &TextureUploader::_render_thread_update_android_gles_texture));
}

bool TextureUploader::_render_thread_ensure_depth_capture(int width, int height) {
    if (width <= 0 || height <= 0 || !gles_surface_ready_) return false;
    if (gles_depth_capture_width_ == width && gles_depth_capture_height_ == height &&
        gles_depth_texture_ && gles_depth_fbo_ &&
        gles_depth_pbos_[0]) {
        return true;
    }

    for (int i = 0; i < GLES_DEPTH_PBO_COUNT; ++i) {
        if (gles_depth_fences_[i]) {
            glDeleteSync(reinterpret_cast<GLsync>(gles_depth_fences_[i]));
            gles_depth_fences_[i] = nullptr;
        }
    }
    if (gles_depth_pbos_[0]) glDeleteBuffers(GLES_DEPTH_PBO_COUNT, gles_depth_pbos_);
    if (gles_depth_fbo_) glDeleteFramebuffers(1, &gles_depth_fbo_);
    if (gles_depth_texture_) glDeleteTextures(1, &gles_depth_texture_);
    std::memset(gles_depth_pbos_, 0, sizeof(gles_depth_pbos_));
    gles_depth_fbo_ = 0;
    gles_depth_texture_ = 0;
    gles_depth_capture_width_ = 0;
    gles_depth_capture_height_ = 0;
    gles_depth_next_pbo_ = 0;
    {
        std::lock_guard<std::mutex> lock(gles_depth_result_mutex_);
        gles_depth_result_.clear();
        gles_depth_result_ready_ = false;
    }

    GLint old_fbo = 0;
    GLint old_texture = 0;
    GLint old_pack_buffer = 0;
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &old_fbo);
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &old_texture);
    glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING, &old_pack_buffer);

    glGenTextures(1, &gles_depth_texture_);
    glBindTexture(GL_TEXTURE_2D, gles_depth_texture_);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, width, height, 0, GL_RGBA, GL_UNSIGNED_BYTE, nullptr);

    glGenFramebuffers(1, &gles_depth_fbo_);
    glBindFramebuffer(GL_FRAMEBUFFER, gles_depth_fbo_);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D,
                           gles_depth_texture_, 0);
    const bool framebuffer_ok = glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE;

    glGenBuffers(GLES_DEPTH_PBO_COUNT, gles_depth_pbos_);
    const GLsizeiptr byte_count = static_cast<GLsizeiptr>(width) * height * 4;
    for (int i = 0; i < GLES_DEPTH_PBO_COUNT; ++i) {
        glBindBuffer(GL_PIXEL_PACK_BUFFER, gles_depth_pbos_[i]);
        glBufferData(GL_PIXEL_PACK_BUFFER, byte_count, nullptr, GL_STREAM_READ);
    }

    glBindBuffer(GL_PIXEL_PACK_BUFFER, old_pack_buffer);
    glBindFramebuffer(GL_FRAMEBUFFER, old_fbo);
    glBindTexture(GL_TEXTURE_2D, old_texture);

    if (!framebuffer_ok || glGetError() != GL_NO_ERROR) {
        NF_LOGE("TextureUploader", "Unable to initialize async GLES depth capture at %dx%d", width, height);
        if (gles_depth_pbos_[0]) glDeleteBuffers(GLES_DEPTH_PBO_COUNT, gles_depth_pbos_);
        if (gles_depth_fbo_) glDeleteFramebuffers(1, &gles_depth_fbo_);
        if (gles_depth_texture_) glDeleteTextures(1, &gles_depth_texture_);
        std::memset(gles_depth_pbos_, 0, sizeof(gles_depth_pbos_));
        gles_depth_fbo_ = 0;
        gles_depth_texture_ = 0;
        return false;
    }

    gles_depth_capture_width_ = width;
    gles_depth_capture_height_ = height;
    NF_LOG("TextureUploader", "Async GLES depth capture ready: %dx%d (%d PBOs, 4x4 prefilter)",
           width, height, GLES_DEPTH_PBO_COUNT);
    return true;
}

void TextureUploader::_render_thread_poll_depth_capture() {
    if (gles_depth_capture_width_ <= 0 || gles_depth_capture_height_ <= 0) return;
    const size_t row_bytes = static_cast<size_t>(gles_depth_capture_width_) * 4;
    const size_t byte_count = row_bytes * gles_depth_capture_height_;
    GLint old_pack_buffer = 0;
    glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING, &old_pack_buffer);

    for (int i = 0; i < GLES_DEPTH_PBO_COUNT; ++i) {
        if (!gles_depth_fences_[i]) continue;
        GLsync fence = reinterpret_cast<GLsync>(gles_depth_fences_[i]);
        GLenum wait = glClientWaitSync(fence, 0, 0);
        if (wait != GL_ALREADY_SIGNALED && wait != GL_CONDITION_SATISFIED) {
            if (wait == GL_WAIT_FAILED) {
                glDeleteSync(fence);
                gles_depth_fences_[i] = nullptr;
            }
            continue;
        }

        glBindBuffer(GL_PIXEL_PACK_BUFFER, gles_depth_pbos_[i]);
        const uint8_t *mapped = static_cast<const uint8_t *>(
            glMapBufferRange(GL_PIXEL_PACK_BUFFER, 0, byte_count, GL_MAP_READ_BIT));
        if (mapped) {
            // The shared external blit vertex shader already flips UV.y before
            // applying SurfaceTexture's matrix. For depth capture this means
            // the framebuffer's bottom row is the source image's TOP row.
            // Keep readback order: reversing it again fed upside-down images
            // to inference (confirmed by captured inputs and CPU replay).
            std::vector<uint8_t> pixels(byte_count);
            std::memcpy(pixels.data(), mapped, byte_count);
            glUnmapBuffer(GL_PIXEL_PACK_BUFFER);
            {
                std::lock_guard<std::mutex> lock(gles_depth_result_mutex_);
                gles_depth_result_ = std::move(pixels);
                gles_depth_result_ready_ = true;
            }
        }
        glDeleteSync(fence);
        gles_depth_fences_[i] = nullptr;
    }
    glBindBuffer(GL_PIXEL_PACK_BUFFER, old_pack_buffer);
}

void TextureUploader::_render_thread_issue_depth_capture(const float *matrix, int width, int height) {
    if (!_render_thread_ensure_depth_capture(width, height)) return;

    int slot = -1;
    for (int offset = 0; offset < GLES_DEPTH_PBO_COUNT; ++offset) {
        int candidate = (gles_depth_next_pbo_ + offset) % GLES_DEPTH_PBO_COUNT;
        if (!gles_depth_fences_[candidate]) {
            slot = candidate;
            break;
        }
    }
    if (slot < 0) {
        static int busy_drops = 0;
        if (++busy_drops <= 3) {
            NF_LOG("TextureUploader", "Async GLES depth capture skipped: all PBOs busy");
        }
        return;
    }

    glBindFramebuffer(GL_FRAMEBUFFER, gles_depth_fbo_);
    glViewport(0, 0, width, height);
    glUseProgram(gles_depth_program_);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_EXTERNAL_OES, gles_oes_texture_);
    glUniform1i(gles_depth_video_uniform_, 0);
    // Fold the crop into the sampling matrix (uv -> crop -> matrix). Before the matrix v = 0 is
    // the bottom of the frame, so the top-left-origin y flips.
    float crop[4];
    {
        std::lock_guard<std::mutex> lock(gles_depth_crop_mutex_);
        memcpy(crop, gles_depth_crop_, sizeof(crop));
    }
    const float c[16] = {crop[2], 0.0f, 0.0f, 0.0f, 0.0f, crop[3], 0.0f, 0.0f,
                         0.0f, 0.0f, 1.0f, 0.0f, crop[0], 1.0f - crop[1] - crop[3], 0.0f, 1.0f};
    float cropped[16];
    for (int col = 0; col < 4; ++col) {
        for (int row = 0; row < 4; ++row) {
            float sum = 0.0f;
            for (int k = 0; k < 4; ++k) sum += matrix[k * 4 + row] * c[col * 4 + k];
            cropped[col * 4 + row] = sum;
        }
    }
    glUniformMatrix4fv(gles_depth_matrix_uniform_, 1, GL_FALSE, cropped);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);

    glBindBuffer(GL_PIXEL_PACK_BUFFER, gles_depth_pbos_[slot]);
    glReadPixels(0, 0, width, height, GL_RGBA, GL_UNSIGNED_BYTE, nullptr);
    glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
    gles_depth_fences_[slot] = reinterpret_cast<void *>(glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0));
    gles_depth_next_pbo_ = (slot + 1) % GLES_DEPTH_PBO_COUNT;
}

namespace {
inline double ms_between(std::chrono::steady_clock::time_point a, std::chrono::steady_clock::time_point b) {
    return std::chrono::duration<double, std::milli>(b - a).count();
}
} // namespace

void TextureUploader::_render_thread_update_android_gles_texture() {
    _render_thread_update_android_gles_texture_impl(false);
}

void TextureUploader::_render_thread_update_android_gles_texture_impl(bool from_xr) {
    const bool browser_surface = browser_open_dispatched_.load();
    BrowserGlState browser_state(browser_surface);
    const auto t_frame_start = std::chrono::steady_clock::now();
    {
        std::lock_guard<std::mutex> lock(gles_surface_mutex_);
        gles_update_queued_ = false;
        // Retire callbacks queued before the diagnostic ownership switch.
        // They must not update the texture between XR copies.
        if (xr_owned_latch_.load() && !from_xr) return;
    }
    if (!gles_surface_texture_java_ || !gles_transform_matrix_java_ || !gles_fbo_ || !gles_blit_program_) return;
    JavaVM *vm = nullptr;
    JNIEnv *env = get_gles_jni_env(vm);
    if (!env || !gles_update_method_ || !gles_transform_method_) return;
    auto update = reinterpret_cast<jmethodID>(gles_update_method_);
    auto transform = reinterpret_cast<jmethodID>(gles_transform_method_);
    auto java_matrix = reinterpret_cast<jfloatArray>(gles_transform_matrix_java_);
    const auto t_update_start = std::chrono::steady_clock::now();
    env->CallVoidMethod((jobject)gles_surface_texture_java_, update);
    const auto t_update_end = std::chrono::steady_clock::now();
    if (env->ExceptionCheck()) {
        env->ExceptionClear();
        static int update_failures = 0;
        if (++update_failures <= 3) NF_LOGE("TextureUploader", "SurfaceTexture updateTexImage failed");
        return;
    }
    float matrix[16]{};
    if(frame_timing_trace_->active() && gles_timestamp_method_) {
        const auto timestamp=env->CallLongMethod((jobject)gles_surface_texture_java_,reinterpret_cast<jmethodID>(gles_timestamp_method_));
        if(env->ExceptionCheck()) {env->ExceptionClear();}
        else {
            const auto pts=frame_timing_trace_->surface_frames.resolve(timestamp);
            if(timestamp>0 && !pts) frame_timing_trace_->record(FrameTimingTrace::UnresolvedSurfaceTimestamp,timestamp);
            last_latched_pts_ns_.store(pts);
            frame_timing_trace_->record(FrameTimingTrace::TextureLatched,pts);
        }
    }
    // Current Surface image is now fixed. Release ONE queued codec output
    // for the NEXT XR poll, rather than racing an independent display tick.
    if (from_xr) {
        std::function<void()> tick;
        { std::lock_guard<std::mutex> lock(xr_pacing_tick_mutex_); tick=xr_pacing_tick_; }
        if(tick) tick(); // Never invoke codec code while holding uploader locks.
    }
    const auto t_transform_start = std::chrono::steady_clock::now();
    env->CallVoidMethod((jobject)gles_surface_texture_java_, transform, java_matrix);
    if (env->ExceptionCheck()) {
        env->ExceptionClear();
        return;
    }
    env->GetFloatArrayRegion(java_matrix, 0, 16, matrix);
    const auto t_transform_end = std::chrono::steady_clock::now();
    {
        std::lock_guard<std::mutex> lock(gles_surface_mutex_);
        memcpy(gles_last_transform_matrix_, matrix, sizeof(matrix));
    }
    // native_direct_mode_ skips the legacy blit entirely (the native XR
    // renderer samples gles_oes_texture_ directly), so the FBO/program/
    // viewport save-restore around it is pure overhead in that mode -
    // 3 glGetIntegerv calls (framebuffer/program bindings are notoriously
    // not cheap client-side reads on most GL drivers) plus 3 matching
    // no-op restores, every single frame, for state nothing touched.
    // Skip it there. _render_thread_issue_depth_capture() below also
    // dirties this same state (leaves gles_depth_fbo_/gles_blit_program_
    // bound without restoring), so still save/restore whenever a depth
    // capture will actually be issued this call, direct mode or not -
    // consumed once, upfront, so this decision and the later exchange()
    // that gates the actual call can never disagree.
    const bool direct_mode = native_direct_mode_.load();
    const bool issue_depth_capture = gles_depth_capture_requested_.exchange(false);
    // A late AI capture runs at the XR provider boundary, potentially after
    // canvas/UI draws. Do not inherit their scissor, blend, colour masks or
    // samplers, and restore real driver bindings so Godot's cache stays valid.
    const bool late_depth_capture = from_xr && issue_depth_capture;
    BrowserGlState depth_state(late_depth_capture);
    GLint late_pack_buffer = 0;
    if (late_depth_capture) {
        glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING, &late_pack_buffer);
        depth_state.prepare_copy();
    }
    const bool needs_gl_state = !direct_mode || issue_depth_capture;

    GLint old_fbo = 0;
    GLint old_viewport[4]{};
    GLint old_program = 0;
    if (needs_gl_state) {
        glGetIntegerv(GL_FRAMEBUFFER_BINDING, &old_fbo);
        glGetIntegerv(GL_VIEWPORT, old_viewport);
        glGetIntegerv(GL_CURRENT_PROGRAM, &old_program);
    }
    GLenum draw_error = GL_NO_ERROR;
    const auto t_blit_start = std::chrono::steady_clock::now();
    if (!direct_mode) {
        browser_state.prepare_copy();
        glBindFramebuffer(GL_FRAMEBUFFER, gles_fbo_);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, gles_output_texture_, 0);
        if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
            NF_LOGE("TextureUploader", "GLES external output framebuffer incomplete");
            glBindFramebuffer(GL_FRAMEBUFFER, old_fbo);
            return;
        }
        glViewport(0, 0, gles_surface_width_, gles_surface_height_);
        glUseProgram(gles_blit_program_);
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_EXTERNAL_OES, gles_oes_texture_);
        glUniform1i(gles_video_uniform_, 0);
        glUniformMatrix4fv(gles_matrix_uniform_, 1, GL_FALSE, matrix);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        draw_error = glGetError();
        // Startup diagnostics only: no frame screenshots, no page text or pixel
        // data in logs, and no ongoing readback in the browser/video pipeline.
        if (browser_surface && browser_probe_frames_++ < 3) {
            GLint pack_buffer = 0, row_length = 0, skip_rows = 0, skip_pixels = 0;
            glGetIntegerv(GL_PIXEL_PACK_BUFFER_BINDING, &pack_buffer);
            glGetIntegerv(GL_PACK_ROW_LENGTH, &row_length);
            glGetIntegerv(GL_PACK_SKIP_ROWS, &skip_rows);
            glGetIntegerv(GL_PACK_SKIP_PIXELS, &skip_pixels);
            glBindBuffer(GL_PIXEL_PACK_BUFFER, 0);
            glPixelStorei(GL_PACK_ROW_LENGTH, 0);
            glPixelStorei(GL_PACK_SKIP_ROWS, 0);
            glPixelStorei(GL_PACK_SKIP_PIXELS, 0);
            int nonblack = 0, opaque = 0;
            for (int y = 1; y <= 3; ++y) for (int x = 1; x <= 3; ++x) {
                unsigned char pixel[4]{};
                glReadPixels(gles_surface_width_ * x / 4, gles_surface_height_ * y / 4,
                    1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
                if (pixel[0] || pixel[1] || pixel[2]) ++nonblack;
                if (pixel[3] > 0) ++opaque;
            }
            const GLenum probe_error = glGetError();
            glBindBuffer(GL_PIXEL_PACK_BUFFER, pack_buffer);
            glPixelStorei(GL_PACK_ROW_LENGTH, row_length);
            glPixelStorei(GL_PACK_SKIP_ROWS, skip_rows);
            glPixelStorei(GL_PACK_SKIP_PIXELS, skip_pixels);
            NF_LOG("BrowserPrototype", "GPU copy probe: nonblack=%d/9 visible_alpha=%d/9 draw_error=0x%x probe_error=0x%x",
                nonblack, opaque, draw_error, probe_error);
        }
    }
    const auto t_blit_end = std::chrono::steady_clock::now();

    // Retire previously queued PBOs without waiting. A new request is issued
    // only after the normal decoder blit, while its OES texture and transform
    // are already current on this render thread.
    _render_thread_poll_depth_capture();
    if (issue_depth_capture) {
        _render_thread_issue_depth_capture(matrix, gles_depth_requested_width_.load(),
                gles_depth_requested_height_.load());
    }

    // The consumer samples both the OES frame and (when AI-3D is active) the
    // native depth-guide texture from a different shared EGL context. Insert
    // the fence after all writes, then flush so the other context can observe
    // and wait on it without a CPU-side stall.
    const auto t_fence_start = std::chrono::steady_clock::now();
    {
        std::lock_guard<std::mutex> lock(gles_surface_mutex_);
        if (gles_oes_ready_fence_) {
            glDeleteSync(reinterpret_cast<GLsync>(gles_oes_ready_fence_));
        }
        gles_oes_ready_fence_ = reinterpret_cast<void *>(glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0));
        glFlush();
    }
    const auto t_fence_end = std::chrono::steady_clock::now();

    if (late_depth_capture) glBindBuffer(GL_PIXEL_PACK_BUFFER, late_pack_buffer);
    if (needs_gl_state) {
        glUseProgram(old_program);
        glBindFramebuffer(GL_FRAMEBUFFER, old_fbo);
        glViewport(old_viewport[0], old_viewport[1], old_viewport[2], old_viewport[3]);
    }
    if (draw_error != GL_NO_ERROR) {
        NF_LOGE("TextureUploader", "GLES external blit failed: 0x%x", draw_error);
        return;
    }
    static int completed_updates = 0;
    if (++completed_updates <= 3) {
        NF_LOG("TextureUploader", "Completed GLES external update #%d (%s)", completed_updates,
            native_direct_mode_.load() ? "native-direct" : "legacy-blit");
    }
    new_frame_available_.store(true);

    // Diagnostic timing (2026-09-06, see texture_uploader.h's comment on
    // gles_timing_sum_*) - only successful completions count, so a spell of
    // early-returns above doesn't skew the average with N/A-cost error paths.
    const auto t_frame_end = std::chrono::steady_clock::now();
    gles_timing_sum_update_ms_ += ms_between(t_update_start, t_update_end);
    gles_timing_sum_transform_ms_ += ms_between(t_transform_start, t_transform_end);
    if (!direct_mode) {
        gles_timing_sum_blit_ms_ += ms_between(t_blit_start, t_blit_end);
        ++gles_timing_blit_count_;
    }
    gles_timing_sum_fence_ms_ += ms_between(t_fence_start, t_fence_end);
    gles_timing_sum_total_ms_ += ms_between(t_frame_start, t_frame_end);
    ++gles_timing_count_;
    if (gles_timing_count_ >= 120) {
        NF_LOG("TextureUploader",
                "GLES update timing avg over %d frames: total=%.3fms updateTexImage=%.3fms "
                "getTransform=%.3fms blit=%.3fms(n=%d) fence/flush=%.3fms (%s)",
                gles_timing_count_,
                gles_timing_sum_total_ms_ / gles_timing_count_,
                gles_timing_sum_update_ms_ / gles_timing_count_,
                gles_timing_sum_transform_ms_ / gles_timing_count_,
                gles_timing_blit_count_ > 0 ? gles_timing_sum_blit_ms_ / gles_timing_blit_count_ : 0.0,
                gles_timing_blit_count_,
                gles_timing_sum_fence_ms_ / gles_timing_count_,
                direct_mode ? "native-direct" : "legacy-blit");
        gles_timing_sum_update_ms_ = 0.0;
        gles_timing_sum_transform_ms_ = 0.0;
        gles_timing_sum_blit_ms_ = 0.0;
        gles_timing_sum_fence_ms_ = 0.0;
        gles_timing_sum_total_ms_ = 0.0;
        gles_timing_count_ = 0;
        gles_timing_blit_count_ = 0;
    }
}

void TextureUploader::update_from_android_image(AImage *image, int width, int height) {
    static int gles_upload_count = 0;
    const int upload_attempt = ++gles_upload_count;
    if (!image || rd || !use_shader_conversion) {
        if (upload_attempt <= 3) {
            NF_LOG("TextureUploader", "GLES upload unavailable: image=%d rd=%d shader=%d",
                image != nullptr, rd != nullptr, use_shader_conversion);
        }
        return;
    }

    RenderingServer *rs = RenderingServer::get_singleton();
    if (!rs || plane_images[0].is_null() || plane_textures[0].is_null()) {
        if (upload_attempt <= 3) {
            NF_LOG("TextureUploader", "GLES textures unavailable: rs=%d image=%d texture=%d",
                rs != nullptr, plane_images[0].is_valid(), plane_textures[0].is_valid());
        }
        return;
    }

    int32_t plane_count = 0;
    if (AImage_getNumberOfPlanes(image, &plane_count) != AMEDIA_OK || plane_count < 3) {
        if (upload_attempt <= 3) {
            NF_LOG("TextureUploader", "GLES image has %d planes; expected YUV_420_888", plane_count);
        }
        return;
    }

    const int plane_widths[3] = { width, width / 2, width / 2 };
    const int plane_heights[3] = { height, height / 2, height / 2 };

    for (int plane = 0; plane < 3; ++plane) {
        uint8_t *source = nullptr;
        int source_length = 0;
        int row_stride = 0;
        int pixel_stride = 0;
        media_status_t data_status = AImage_getPlaneData(image, plane, &source, &source_length);
        media_status_t row_status = AImage_getPlaneRowStride(image, plane, &row_stride);
        media_status_t pixel_status = AImage_getPlanePixelStride(image, plane, &pixel_stride);
        if (data_status != AMEDIA_OK || row_status != AMEDIA_OK || pixel_status != AMEDIA_OK ||
            !source || row_stride <= 0 || pixel_stride <= 0) {
            if (upload_attempt <= 3) {
                NF_LOG("TextureUploader", "GLES plane %d unavailable: data=%d row=%d pixel=%d ptr=%d stride=%d/%d",
                    plane, data_status, row_status, pixel_status, source != nullptr, row_stride, pixel_stride);
            }
            return;
        }

        const int packed_size = plane_widths[plane] * plane_heights[plane];
        if (plane_buffers[plane].size() != packed_size) {
            plane_buffers[plane].resize(packed_size);
        }
        uint8_t *destination = plane_buffers[plane].ptrw();
        for (int row = 0; row < plane_heights[plane]; ++row) {
            const int source_offset = row * row_stride;
            if (source_offset >= source_length) return;
            for (int column = 0; column < plane_widths[plane]; ++column) {
                const int source_index = source_offset + column * pixel_stride;
                if (source_index >= source_length) return;
                destination[row * plane_widths[plane] + column] = source[source_index];
            }
        }

        plane_images[plane]->set_data(
            plane_widths[plane], plane_heights[plane], false, Image::FORMAT_L8, plane_buffers[plane]);
        rs->texture_2d_update(plane_textures[plane]->get_rid(), plane_images[plane], 0);
    }

    new_frame_available_.store(true);
    if (upload_attempt <= 3) {
        NF_LOG("TextureUploader", "GLES YUV upload #%d: %dx%d", upload_attempt, width, height);
    }
}

void TextureUploader::update_from_android_rgba_image(AImage *image, int width, int height) {
    if (!image || !use_shader_conversion) return;

    uint8_t *source = nullptr;
    int source_length = 0;
    int row_stride = 0;
    int pixel_stride = 0;
    if (AImage_getPlaneData(image, 0, &source, &source_length) != AMEDIA_OK ||
        AImage_getPlaneRowStride(image, 0, &row_stride) != AMEDIA_OK ||
        AImage_getPlanePixelStride(image, 0, &pixel_stride) != AMEDIA_OK ||
        !source || row_stride < width * 4 || pixel_stride != 4) {
        return;
    }

    PackedByteArray rgba;
    rgba.resize(width * height * 4);
    uint8_t *destination = rgba.ptrw();
    for (int row = 0; row < height; ++row) {
        const int source_offset = row * row_stride;
        if (source_offset + width * 4 > source_length) return;
        memcpy(destination + row * width * 4, source + source_offset, width * 4);
    }
    update_from_raw_bgra(width, height, rgba.ptr(), rgba.size());
    new_frame_available_.store(true);
}
#endif

void TextureUploader::perform_gpu_update() {
    if (!rd) return;
    std::lock_guard<godot::Mutex> lock(*(texture_mutex.ptr()));
    if (pending_gpu_update.exchange(false)) {
        static int gpu_update_count = 0;
        if (++gpu_update_count <= 3) {
            NF_LOG("TextureUploader",
                "perform_gpu_update #%d: tex0=%d tex1=%d tex2=%d",
                gpu_update_count,
                rd_texture_rid[0].is_valid(), rd_texture_rid[1].is_valid(), rd_texture_rid[2].is_valid());
        }
        if (rd_texture_rid[0].is_valid())
            rd->texture_update(rd_texture_rid[0], 0, rd_texture_buffers[0]);
        if (rd_texture_rid[1].is_valid())
            rd->texture_update(rd_texture_rid[1], 0, rd_texture_buffers[1]);
        if (!is_nv12 && rd_texture_rid[2].is_valid())
            rd->texture_update(rd_texture_rid[2], 0, rd_texture_buffers[2]);
        new_frame_available_.store(true);
    }
}

void TextureUploader::cleanup() {
    // HDR mode is connection-scoped. Do not let a previous session's PQ flag
    // survive in the persistent uploader/material while the next decoder is
    // being created (the protocol will set it again if that stream is HDR).
    current_color_transfer_type_.store(0);
    RenderingServer *rs = RenderingServer::get_singleton();
    if (!rs) return;
    rs->call_on_render_thread(callable_mp(this, &TextureUploader::_render_thread_cleanup));
}

void TextureUploader::_render_thread_cleanup() {
    std::lock_guard<godot::Mutex> lock(*(texture_mutex.ptr()));
    if (shader_material.is_valid()) {
        shader_material->set_shader_parameter("color_transfer_type", 0);
    }
#ifdef __ANDROID__
    _render_thread_destroy_android_gles_surface();
    _render_thread_destroy_pyrowave_gpu();
#endif
    if (rd) {
        // Deliberately NOT freeing rd_texture_rid[i]/rs_texture_rid[i] here - this runs
        // on every restart (called from StreamConnection::_cb_decoder_cleanup(), not just
        // final teardown), and unconditionally destroying them with no grace period hits
        // the same compositor-timeline use-after-free as _render_thread_import_native_rt()'s
        // per-frame case above (confirmed via VK_LAYER_KHRONOS_validation,
        // VUID-vkDestroyImage-image-01000). pending_native_tex_free_ is deliberately left
        // untouched too - the next session's frame imports will keep draining it normally,
        // generation doesn't matter to that queue.
        for (int i = 0; i < 3; i++) {
            rd_texture_wrappers[i].unref();
            rs_texture_rid[i] = RID();
            rd_texture_rid[i] = RID();
        }
        rd = nullptr;
    }
    use_shader_conversion = false;
#ifdef __ANDROID__
    native_direct_mode_.store(false);
#endif
}

#ifdef __ANDROID__
void TextureUploader::_render_thread_destroy_android_gles_surface() {
    if (!gles_decoder_window_ && !gles_surface_texture_java_ &&
            !gles_blit_program_ && !gles_depth_program_) return;
    JavaVM *vm = nullptr;
    JNIEnv *env = get_gles_jni_env(vm);
    if (gles_decoder_window_) {
        NF_LOG("TextureUploader", "Destroying GLES decoder surface %p",
            static_cast<void *>(gles_decoder_window_));
        ANativeWindow_release(gles_decoder_window_);
        gles_decoder_window_ = nullptr;
    }
    if (env && gles_surface_texture_java_) {
        auto release = reinterpret_cast<jmethodID>(gles_release_method_);
        if (release) env->CallVoidMethod((jobject)gles_surface_texture_java_, release);
        if (env->ExceptionCheck()) env->ExceptionClear();
        env->DeleteGlobalRef((jobject)gles_surface_texture_java_);
    }
    if (env && gles_transform_matrix_java_)
        env->DeleteGlobalRef((jfloatArray)gles_transform_matrix_java_);
    gles_surface_texture_java_ = nullptr;
    gles_transform_matrix_java_ = nullptr;
    gles_update_method_ = nullptr;
    gles_timestamp_method_ = nullptr;
    gles_transform_method_ = nullptr;
    gles_release_method_ = nullptr;
    for (int i = 0; i < GLES_DEPTH_PBO_COUNT; ++i) {
        if (gles_depth_fences_[i]) {
            glDeleteSync(reinterpret_cast<GLsync>(gles_depth_fences_[i]));
            gles_depth_fences_[i] = nullptr;
        }
    }
    if (gles_oes_ready_fence_) {
        glDeleteSync(reinterpret_cast<GLsync>(gles_oes_ready_fence_));
        gles_oes_ready_fence_ = nullptr;
    }
    if (gles_depth_pbos_[0]) glDeleteBuffers(GLES_DEPTH_PBO_COUNT, gles_depth_pbos_);
    if (gles_depth_fbo_) glDeleteFramebuffers(1, &gles_depth_fbo_);
    if (gles_depth_texture_) glDeleteTextures(1, &gles_depth_texture_);
    if (gles_fbo_) glDeleteFramebuffers(1, &gles_fbo_);
    if (gles_output_texture_) glDeleteTextures(1, &gles_output_texture_);
    if (gles_oes_texture_) glDeleteTextures(1, &gles_oes_texture_);
    if (gles_blit_program_) glDeleteProgram(gles_blit_program_);
    if (gles_depth_program_) glDeleteProgram(gles_depth_program_);
    gles_fbo_ = 0;
    gles_output_texture_ = 0;
    gles_oes_texture_ = 0;
    gles_blit_program_ = 0;
    gles_depth_program_ = 0;
    gles_video_uniform_ = -1;
    gles_matrix_uniform_ = -1;
    gles_depth_video_uniform_ = -1;
    gles_depth_matrix_uniform_ = -1;
    std::memset(gles_depth_pbos_, 0, sizeof(gles_depth_pbos_));
    gles_depth_fbo_ = 0;
    gles_depth_texture_ = 0;
    gles_depth_capture_width_ = 0;
    gles_depth_capture_height_ = 0;
    gles_depth_next_pbo_ = 0;
    gles_depth_capture_requested_.store(false);
    {
        std::lock_guard<std::mutex> result_lock(gles_depth_result_mutex_);
        gles_depth_result_.clear();
        gles_depth_result_ready_ = false;
    }
    std::lock_guard<std::mutex> surface_lock(gles_surface_mutex_);
    gles_surface_ready_ = false;
    xr_owned_latch_.store(false);
    gles_surface_owner_context_ = nullptr;
    gles_surface_failed_ = false;
    gles_update_queued_ = false;
}

namespace {
struct PyroEgl {
    PFNEGLGETNATIVECLIENTBUFFERANDROIDPROC getNativeClientBuffer = nullptr;
    PFNEGLCREATEIMAGEKHRPROC createImage = nullptr;
    PFNEGLDESTROYIMAGEKHRPROC destroyImage = nullptr;
    PFNEGLCREATESYNCKHRPROC createSync = nullptr;
    PFNEGLDESTROYSYNCKHRPROC destroySync = nullptr;
    PFNEGLWAITSYNCKHRPROC waitSync = nullptr;
    PFNEGLDUPNATIVEFENCEFDANDROIDPROC dupNativeFenceFd = nullptr;
    PFNGLEGLIMAGETARGETTEXTURE2DOESPROC imageTargetTexture2D = nullptr;
};

const PyroEgl *pyro_egl() {
    static PyroEgl egl;
    static bool loaded = false;
    if (!loaded) {
        loaded = true;
        egl.getNativeClientBuffer = (PFNEGLGETNATIVECLIENTBUFFERANDROIDPROC)eglGetProcAddress("eglGetNativeClientBufferANDROID");
        egl.createImage = (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
        egl.destroyImage = (PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
        egl.createSync = (PFNEGLCREATESYNCKHRPROC)eglGetProcAddress("eglCreateSyncKHR");
        egl.destroySync = (PFNEGLDESTROYSYNCKHRPROC)eglGetProcAddress("eglDestroySyncKHR");
        egl.waitSync = (PFNEGLWAITSYNCKHRPROC)eglGetProcAddress("eglWaitSyncKHR");
        egl.dupNativeFenceFd = (PFNEGLDUPNATIVEFENCEFDANDROIDPROC)eglGetProcAddress("eglDupNativeFenceFDANDROID");
        egl.imageTargetTexture2D = (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)eglGetProcAddress("glEGLImageTargetTexture2DOES");
    }
    bool complete = egl.getNativeClientBuffer && egl.createImage && egl.destroyImage && egl.createSync &&
                    egl.destroySync && egl.waitSync && egl.dupNativeFenceFd && egl.imageTargetTexture2D;
    return complete ? &egl : nullptr;
}

void pyro_wait_and_close_fd(int fd) {
    if (fd < 0) return;
    pollfd p = { fd, POLLIN, 0 };
    poll(&p, 1, 1000);
    close(fd);
}
} // namespace

bool TextureUploader::setup_pyrowave_gpu_output(int width, int height, AHardwareBuffer *const *buffers, int count) {
    RenderingServer *rs = RenderingServer::get_singleton();
    if (!rs || count != PYRO_SLOT_COUNT) return false;
    {
        std::lock_guard<std::mutex> lock(pyro_mutex_);
        for (int i = 0; i < PYRO_SLOT_COUNT; i++) pyro_setup_buffers_[i] = buffers[i];
        pyro_width_ = width;
        pyro_height_ = height;
        pyro_setup_done_ = false;
        pyro_setup_ok_ = false;
    }
    rs->call_on_render_thread(callable_mp(this, &TextureUploader::_render_thread_setup_pyrowave_gpu));
    std::unique_lock<std::mutex> lock(pyro_mutex_);
    if (!pyro_cv_.wait_for(lock, std::chrono::seconds(5), [this] { return pyro_setup_done_; })) {
        NF_LOGE("TextureUploader", "Timed out importing PyroWave output ring into GLES");
        return false;
    }
    return pyro_setup_ok_;
}

void TextureUploader::_render_thread_setup_pyrowave_gpu() {
    _render_thread_destroy_pyrowave_gpu();

    AHardwareBuffer *buffers[PYRO_SLOT_COUNT];
    int width, height;
    {
        std::lock_guard<std::mutex> lock(pyro_mutex_);
        for (int i = 0; i < PYRO_SLOT_COUNT; i++) buffers[i] = pyro_setup_buffers_[i];
        width = pyro_width_;
        height = pyro_height_;
    }
    auto finish = [this](bool ok) {
        std::lock_guard<std::mutex> lock(pyro_mutex_);
        for (auto &b : pyro_setup_buffers_) b = nullptr;
        pyro_setup_ok_ = ok;
        pyro_setup_done_ = true;
        pyro_cv_.notify_all();
    };

    const PyroEgl *egl = pyro_egl();
    EGLDisplay display = eglGetCurrentDisplay();
    if (!egl || display == EGL_NO_DISPLAY) {
        NF_LOGE("TextureUploader", "PyroWave GPU output: EGL image/fence extensions unavailable");
        finish(false);
        return;
    }

    // Each EGLImage holds its own reference to its AHardwareBuffer.
    const EGLint image_attribs[] = { EGL_IMAGE_PRESERVED_KHR, EGL_TRUE, EGL_NONE };
    for (int i = 0; i < PYRO_SLOT_COUNT; i++) {
        EGLClientBuffer client_buffer = egl->getNativeClientBuffer(buffers[i]);
        EGLImageKHR image = client_buffer
            ? egl->createImage(display, EGL_NO_CONTEXT, EGL_NATIVE_BUFFER_ANDROID, client_buffer, image_attribs)
            : EGL_NO_IMAGE_KHR;
        if (image == EGL_NO_IMAGE_KHR) {
            NF_LOGE("TextureUploader", "PyroWave GPU output: eglCreateImageKHR failed for slot %d (0x%x)", i, eglGetError());
            _render_thread_destroy_pyrowave_gpu();
            finish(false);
            return;
        }
        pyro_images_[i] = image;
    }

    GLint previous_binding = 0;
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &previous_binding);
    glGenTextures(1, &pyro_texture_);
    glBindTexture(GL_TEXTURE_2D, pyro_texture_);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    egl->imageTargetTexture2D(GL_TEXTURE_2D, (GLeglImageOES)pyro_images_[0]);
    GLenum gl_error = glGetError();
    glBindTexture(GL_TEXTURE_2D, (GLuint)previous_binding);
    if (gl_error != GL_NO_ERROR) {
        NF_LOGE("TextureUploader", "PyroWave GPU output: glEGLImageTargetTexture2DOES failed (0x%x)", gl_error);
        _render_thread_destroy_pyrowave_gpu();
        finish(false);
        return;
    }

    // Same stable-RID wiring as the MediaCodec GLES path above.
    RenderingServer *rs = RenderingServer::get_singleton();
    PackedByteArray placeholder_data;
    placeholder_data.resize(width * height * 4);
    placeholder_data.fill(0);
    Ref<Image> placeholder = Image::create_from_data(width, height, false, Image::FORMAT_RGBA8, placeholder_data);
    plane_textures[0] = ImageTexture::create_from_image(placeholder);
    RID native_texture = rs->texture_create_from_native_handle(
        RenderingServer::TEXTURE_TYPE_2D, Image::FORMAT_RGBA8, (uint64_t)pyro_texture_, width, height, 1);
    if (!native_texture.is_valid() || plane_textures[0].is_null()) {
        NF_LOGE("TextureUploader", "PyroWave GPU output: Godot refused native texture");
        _render_thread_destroy_pyrowave_gpu();
        finish(false);
        return;
    }
    rs->texture_replace(plane_textures[0]->get_rid(), native_texture);
    use_shader_conversion = true;
    is_nv12 = false;
    current_width = width;
    current_height = height;
    ensure_shader_material();
    shader_material->set_shader_parameter("tex_y", plane_textures[0]);
    shader_material->set_shader_parameter("is_semi_planar", false);
    shader_material->set_shader_parameter("is_nv12_rd", false);
    shader_material->set_shader_parameter("color_matrix_type", 3);
    shader_material->set_shader_parameter("color_range", 1);
    shader_material->set_shader_parameter("swap_uv", false);

    {
        std::lock_guard<std::mutex> lock(pyro_mutex_);
        for (int i = 0; i < PYRO_SLOT_COUNT; i++) {
            pyro_state_[i] = PYRO_SLOT_FREE;
            pyro_release_fd_[i] = -1;
        }
        // The texture already points at slot 0, so treat it as bound; it is released
        // (with a fence) the first time a real frame is presented.
        pyro_state_[0] = PYRO_SLOT_BOUND;
        pyro_bound_slot_ = 0;
        pyro_next_slot_ = 1;
        pyro_pending_slot_ = -1;
        pyro_pending_fd_ = -1;
        pyro_present_queued_ = false;
        pyro_active_ = true;
    }
    NF_LOG("TextureUploader", "PyroWave GPU output ready: %dx%d, %d-slot EGLImage ring", width, height, PYRO_SLOT_COUNT);
    finish(true);
}

int TextureUploader::acquire_pyrowave_gpu_slot(int *release_fd) {
    *release_fd = -1;
    std::lock_guard<std::mutex> lock(pyro_mutex_);
    if (!pyro_active_) return -1;
    for (int n = 0; n < PYRO_SLOT_COUNT; n++) {
        int i = (pyro_next_slot_ + n) % PYRO_SLOT_COUNT;
        if (pyro_state_[i] == PYRO_SLOT_FREE) {
            pyro_state_[i] = PYRO_SLOT_DECODING;
            *release_fd = pyro_release_fd_[i];
            pyro_release_fd_[i] = -1;
            pyro_next_slot_ = (i + 1) % PYRO_SLOT_COUNT;
            return i;
        }
    }
    return -1;
}

void TextureUploader::abandon_pyrowave_gpu_slot(int slot, int release_fd) {
    std::lock_guard<std::mutex> lock(pyro_mutex_);
    if (!pyro_active_ || slot < 0 || slot >= PYRO_SLOT_COUNT || pyro_state_[slot] != PYRO_SLOT_DECODING) {
        if (release_fd >= 0) close(release_fd);
        return;
    }
    pyro_state_[slot] = PYRO_SLOT_FREE;
    pyro_release_fd_[slot] = release_fd;
}

void TextureUploader::present_pyrowave_gpu_slot(int slot, int ready_fd) {
    RenderingServer *rs = RenderingServer::get_singleton();
    bool queue_callback = false;
    {
        std::lock_guard<std::mutex> lock(pyro_mutex_);
        if (!rs || !pyro_active_ || slot < 0 || slot >= PYRO_SLOT_COUNT) {
            if (ready_fd >= 0) close(ready_fd);
            return;
        }
        // A frame the render thread never picked up is simply superseded: GLES never
        // sampled it, so it goes straight back to FREE with no release fence. Later
        // Vulkan writes to it are ordered after this one on the same queue.
        if (pyro_pending_slot_ >= 0) {
            if (pyro_pending_fd_ >= 0) close(pyro_pending_fd_);
            pyro_state_[pyro_pending_slot_] = PYRO_SLOT_FREE;
        }
        pyro_pending_slot_ = slot;
        pyro_pending_fd_ = ready_fd;
        pyro_state_[slot] = PYRO_SLOT_PENDING;
        if (!pyro_present_queued_) {
            pyro_present_queued_ = true;
            queue_callback = true;
        }
    }
    // Outside the lock: in single-threaded rendering this can run the callback inline.
    if (queue_callback) {
        rs->call_on_render_thread(callable_mp(this, &TextureUploader::_render_thread_present_pyrowave_gpu));
    }
}

void TextureUploader::_render_thread_present_pyrowave_gpu() {
    int slot, ready_fd;
    {
        std::lock_guard<std::mutex> lock(pyro_mutex_);
        pyro_present_queued_ = false;
        slot = pyro_pending_slot_;
        ready_fd = pyro_pending_fd_;
        pyro_pending_slot_ = -1;
        pyro_pending_fd_ = -1;
        if (!pyro_active_ || slot < 0 || !pyro_texture_) {
            if (ready_fd >= 0) close(ready_fd);
            return;
        }
    }

    const PyroEgl *egl = pyro_egl();
    EGLDisplay display = eglGetCurrentDisplay();

    // GPU-side wait: everything Godot draws after this point waits for the Vulkan write.
    if (ready_fd >= 0) {
        const EGLint attribs[] = { EGL_SYNC_NATIVE_FENCE_FD_ANDROID, ready_fd, EGL_NONE };
        EGLSyncKHR sync = egl->createSync(display, EGL_SYNC_NATIVE_FENCE_ANDROID, attribs);
        if (sync != EGL_NO_SYNC_KHR) {
            egl->waitSync(display, sync, 0); // EGL now owns ready_fd
            egl->destroySync(display, sync);
        } else {
            pyro_wait_and_close_fd(ready_fd);
        }
    }

    GLint previous_binding = 0;
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &previous_binding);
    glBindTexture(GL_TEXTURE_2D, pyro_texture_);
    egl->imageTargetTexture2D(GL_TEXTURE_2D, (GLeglImageOES)pyro_images_[slot]);
    glBindTexture(GL_TEXTURE_2D, (GLuint)previous_binding);

    int previous_slot;
    {
        std::lock_guard<std::mutex> lock(pyro_mutex_);
        previous_slot = pyro_bound_slot_;
        pyro_bound_slot_ = slot;
        pyro_state_[slot] = PYRO_SLOT_BOUND;
    }

    // Every draw that could have sampled the previous slot has already been issued, so
    // a fence here covers them all. Vulkan waits on it before writing that slot again.
    if (previous_slot >= 0 && previous_slot != slot) {
        int release_fd = -1;
        EGLSyncKHR release = egl->createSync(display, EGL_SYNC_NATIVE_FENCE_ANDROID, nullptr);
        if (release != EGL_NO_SYNC_KHR) {
            glFlush();
            release_fd = egl->dupNativeFenceFd(display, release);
            egl->destroySync(display, release);
        }
        if (release_fd < 0) {
            glFinish();
        }
        std::lock_guard<std::mutex> lock(pyro_mutex_);
        if (pyro_release_fd_[previous_slot] >= 0) close(pyro_release_fd_[previous_slot]);
        pyro_release_fd_[previous_slot] = release_fd;
        pyro_state_[previous_slot] = PYRO_SLOT_FREE;
    }

    new_frame_available_.store(true);
}

void TextureUploader::teardown_pyrowave_gpu_output() {
    {
        std::lock_guard<std::mutex> lock(pyro_mutex_);
        pyro_active_ = false;
    }
    RenderingServer *rs = RenderingServer::get_singleton();
    if (rs) {
        rs->call_on_render_thread(callable_mp(this, &TextureUploader::_render_thread_destroy_pyrowave_gpu));
    }
}

void TextureUploader::_render_thread_destroy_pyrowave_gpu() {
    {
        std::lock_guard<std::mutex> lock(pyro_mutex_);
        pyro_active_ = false;
        if (pyro_pending_fd_ >= 0) close(pyro_pending_fd_);
        pyro_pending_fd_ = -1;
        pyro_pending_slot_ = -1;
        for (int i = 0; i < PYRO_SLOT_COUNT; i++) {
            if (pyro_release_fd_[i] >= 0) close(pyro_release_fd_[i]);
            pyro_release_fd_[i] = -1;
            pyro_state_[i] = PYRO_SLOT_FREE;
        }
        pyro_bound_slot_ = -1;
    }
    const PyroEgl *egl = pyro_egl();
    EGLDisplay display = eglGetCurrentDisplay();
    for (auto &image : pyro_images_) {
        if (image && egl && display != EGL_NO_DISPLAY) egl->destroyImage(display, (EGLImageKHR)image);
        image = nullptr;
    }
    if (pyro_texture_) {
        glDeleteTextures(1, &pyro_texture_);
        pyro_texture_ = 0;
    }
}
#endif

bool TextureUploader::supports_native_depth_capture() {
#ifdef __ANDROID__
    std::lock_guard<std::mutex> lock(gles_surface_mutex_);
    return gles_surface_ready_ && gles_oes_texture_ != 0 &&
            gles_blit_program_ != 0 && gles_depth_program_ != 0;
#else
    return false;
#endif
}

void TextureUploader::set_native_depth_capture_crop(PackedFloat32Array crop) {
#ifdef __ANDROID__
    std::lock_guard<std::mutex> lock(gles_depth_crop_mutex_);
    if (crop.size() == 4 && crop[2] > 0.0f && crop[3] > 0.0f) {
        for (int i = 0; i < 4; ++i) gles_depth_crop_[i] = crop[i];
    } else {
        gles_depth_crop_[0] = gles_depth_crop_[1] = 0.0f;
        gles_depth_crop_[2] = gles_depth_crop_[3] = 1.0f;
    }
#else
    (void)crop;
#endif
}

void TextureUploader::request_native_depth_capture(int width, int height) {
#ifdef __ANDROID__
    if (width <= 0 || width > 1024 || height <= 0 || height > 1024) return;
    gles_depth_requested_width_.store(width);
    gles_depth_requested_height_.store(height);
    gles_depth_capture_requested_.store(true);
#else
    (void)width;
    (void)height;
#endif
}

PackedByteArray TextureUploader::consume_native_depth_capture() {
    PackedByteArray result;
#ifdef __ANDROID__
    std::lock_guard<std::mutex> lock(gles_depth_result_mutex_);
    if (!gles_depth_result_ready_ || gles_depth_result_.empty()) return result;
    result.resize(static_cast<int64_t>(gles_depth_result_.size()));
    std::memcpy(result.ptrw(), gles_depth_result_.data(), gles_depth_result_.size());
    gles_depth_result_ready_ = false;
#endif
    return result;
}

void TextureUploader::begin_frame_timing_trace() {
    last_latched_pts_ns_.store(0);
    frame_timing_trace_->begin();
    auto *rs=RenderingServer::get_singleton();
    const auto callback=callable_mp(this,&TextureUploader::sample_rendered_frame);
    if(rs && !rs->is_connected("frame_post_draw",callback)) rs->connect("frame_post_draw",callback);
}

bool TextureUploader::set_frame_paced_gles(bool enabled) {
#ifdef __ANDROID__
    auto *rs=RenderingServer::get_singleton();if(!rs)return false;
    const auto callback=callable_mp(this,&TextureUploader::schedule_frame_paced_gles_update);
    frame_paced_gles_.store(enabled);
    frame_paced_pending_.store(enabled);
    if(enabled && !rs->is_connected("frame_pre_draw",callback))rs->connect("frame_pre_draw",callback);
    if(!enabled && rs->is_connected("frame_pre_draw",callback))rs->disconnect("frame_pre_draw",callback);
    return true;
#else
    (void)enabled;return false;
#endif
}

void TextureUploader::set_xr_pacing_tick(std::function<void()> tick) {
    std::lock_guard<std::mutex> lock(xr_pacing_tick_mutex_);
    xr_pacing_tick_=std::move(tick);
}

bool TextureUploader::get_xr_owned_latch() const {
#ifdef __ANDROID__
    return xr_owned_latch_.load();
#else
    return false;
#endif
}

bool TextureUploader::set_xr_owned_latch(bool enabled) {
#ifdef __ANDROID__
    std::lock_guard<std::mutex> lock(gles_surface_mutex_);
    if (enabled && (!gles_surface_ready_ || !native_direct_mode_.load() ||
            browser_open_dispatched_.load() || frame_paced_gles_.load())) return false;
    xr_owned_latch_.store(enabled);
    return true;
#else
    return !enabled;
#endif
}

void TextureUploader::schedule_frame_paced_gles_update() {
#ifdef __ANDROID__
    if(xr_owned_latch_.load() || !frame_paced_gles_.load() || !frame_paced_pending_.exchange(false))return;
    auto *rs=RenderingServer::get_singleton();if(!rs)return;
    {
        std::lock_guard<std::mutex> lock(gles_surface_mutex_);
        if(!gles_surface_ready_)return;
        if(gles_update_queued_){frame_paced_pending_.store(true);return;}
        gles_update_queued_=true;
    }
    // The signal can run on the main thread with a separate render worker.
    // Queue before draw instead of assuming the current thread owns EGL.
    rs->call_on_render_thread(callable_mp(this,&TextureUploader::_render_thread_update_android_gles_texture));
#endif
}

void TextureUploader::sample_latched_frame() {
    frame_timing_trace_->record(FrameTimingTrace::AppSample,last_latched_pts_ns_.load());
}

int64_t TextureUploader::sample_native_xr_frame(int stage, int64_t pts) {
    if(!frame_timing_trace_->active())return 0;
    if(stage!=FrameTimingTrace::XrSourceSample && stage!=FrameTimingTrace::XrLayerFrame && stage!=FrameTimingTrace::XrPredictedDisplay && stage!=FrameTimingTrace::XrPredictedPeriod)return 0;
    if(pts<0)pts=last_latched_pts_ns_.load();
    if(pts>0)frame_timing_trace_->record(static_cast<FrameTimingTrace::Stage>(stage),pts);
    return pts;
}

Dictionary TextureUploader::latch_native_xr_frame_state() {
#ifdef __ANDROID__
    bool pending=false;
    {
        std::lock_guard<std::mutex> lock(gles_surface_mutex_);
        if (!gles_surface_ready_ || !native_direct_mode_.load() || browser_open_dispatched_.load() ||
                !gles_surface_owner_context_ || reinterpret_cast<void *>(eglGetCurrentContext())!=gles_surface_owner_context_) {
            frame_timing_trace_->record(FrameTimingTrace::XrLateLatchUnavailable,1);
            return Dictionary();
        }
        // Poll once at each XR copy in exclusive mode. A release notification
        // is not a Surface readiness notification: retrying each XR frame also
        // covers a buffer that became ready after the previous poll. No wait,
        // extra queue or delay target is introduced by this experiment.
        pending=xr_owned_latch_.load() || gles_update_queued_;
    }
    // Called on the SurfaceTexture's owning Godot GL context, immediately
    // before native XR switches to its shared context. No waits or buffering.
    frame_timing_trace_->record(FrameTimingTrace::XrLateLatchCheck,pending ? 1 : 0);
    if (pending) _render_thread_update_android_gles_texture_impl(true);
    return consume_native_xr_frame_state();
#else
    return Dictionary();
#endif
}

Dictionary TextureUploader::consume_native_xr_frame_state() {
    Dictionary state;
#ifdef __ANDROID__
    PackedFloat32Array matrix;
    matrix.resize(16);
    std::lock_guard<std::mutex> lock(gles_surface_mutex_);
    if(!gles_surface_ready_)return state;
    memcpy(matrix.ptrw(),gles_last_transform_matrix_,sizeof(gles_last_transform_matrix_));
    state["matrix"]=matrix;
    // Capture these after any AI capture-buffer reallocation in this latch.
    // The consumer must not draw with a guide ID saved earlier by GDScript.
    state["depth_guide_texture_id"]=static_cast<int64_t>(gles_depth_texture_);
    state["color_transfer_type"]=current_color_transfer_type_.load();
    state["fence"]=static_cast<int64_t>(reinterpret_cast<uint64_t>(gles_oes_ready_fence_));
    gles_oes_ready_fence_=nullptr;
#endif
    return state;
}

void TextureUploader::sample_rendered_frame() {
    frame_timing_trace_->record(FrameTimingTrace::RenderPostDraw,last_latched_pts_ns_.load());
}

Dictionary TextureUploader::end_frame_timing_trace() {
    size_t dropped=0;
    const auto snapshot=frame_timing_trace_->end(dropped);
    auto *rs=RenderingServer::get_singleton();
    const auto callback=callable_mp(this,&TextureUploader::sample_rendered_frame);
    if(rs && rs->is_connected("frame_post_draw",callback)) rs->disconnect("frame_post_draw",callback);
    Array rows;
    for(const auto &row:snapshot) {
        Array values;
        for(auto value:row) values.push_back(value);
        rows.push_back(values);
    }
    Dictionary result;
    result["columns"]=Array::make("stage","steady_ns","pts_ns");
    result["stages"]=Array::make("unused","codec_output_available","surface_release_call","texture_latched","app_sample","render_post_draw","xr_source_sample","xr_layer_frame","xr_predicted_display_time","xr_predicted_display_period","presentation_gate_watchdog_fallback","xr_late_latch_check","xr_late_latch_unavailable","codec_output_discarded","android_display_callback","unused15","unused16","unused17","surface_timestamp_assigned","display_worker_busy","display_pacing_fallback");
    result["unresolved_surface_timestamp_stage"]=98;
    result["xr_time_domain"]="Stage 8 payload is OpenXR XrTime; do not subtract from steady_ns or media PTS without explicit clock conversion";
    result["rows"]=rows;
    result["dropped"]=(int64_t)dropped;
    result["measurement"]="CPU decode/release/latch timing, not physical panel scanout";
    return result;
}

void TextureUploader::_bind_methods() {
    ClassDB::bind_method(D_METHOD("set_frame_paced_gles","enabled"), &TextureUploader::set_frame_paced_gles);
    ClassDB::bind_method(D_METHOD("get_frame_paced_gles"), &TextureUploader::get_frame_paced_gles);
    ClassDB::bind_method(D_METHOD("begin_frame_timing_trace"), &TextureUploader::begin_frame_timing_trace);
    ClassDB::bind_method(D_METHOD("end_frame_timing_trace"), &TextureUploader::end_frame_timing_trace);
    ClassDB::bind_method(D_METHOD("sample_latched_frame"), &TextureUploader::sample_latched_frame);
    ClassDB::bind_method(D_METHOD("sample_native_xr_frame","stage","pts"), &TextureUploader::sample_native_xr_frame);
    ClassDB::bind_method(D_METHOD("consume_native_xr_frame_state"), &TextureUploader::consume_native_xr_frame_state);
    ClassDB::bind_method(D_METHOD("latch_native_xr_frame_state"), &TextureUploader::latch_native_xr_frame_state);
    ClassDB::bind_method(D_METHOD("get_xr_owned_latch"), &TextureUploader::get_xr_owned_latch);
    ClassDB::bind_method(D_METHOD("set_xr_owned_latch", "enabled"), &TextureUploader::set_xr_owned_latch);
    ClassDB::bind_method(D_METHOD("start_browser_prototype", "width", "height"), &TextureUploader::start_browser_prototype, DEFVAL(1920), DEFVAL(1080));
    ClassDB::bind_method(D_METHOD("resize_browser_prototype", "width", "height"), &TextureUploader::resize_browser_prototype);
    ClassDB::bind_method(D_METHOD("get_browser_surface_size"), &TextureUploader::get_browser_surface_size);
    ClassDB::bind_method(D_METHOD("set_browser_id", "id"), &TextureUploader::set_browser_id);
    ClassDB::bind_method(D_METHOD("get_browser_id"), &TextureUploader::get_browser_id);
    ClassDB::bind_method(D_METHOD("close_browser_prototype"), &TextureUploader::close_browser_prototype);
    ClassDB::bind_method(D_METHOD("poll_browser_prototype"), &TextureUploader::poll_browser_prototype);
    ClassDB::bind_method(D_METHOD("browser_pointer", "x", "y", "action"), &TextureUploader::browser_pointer);
    ClassDB::bind_method(D_METHOD("browser_key", "code", "pressed", "modifiers"), &TextureUploader::browser_key);
    ClassDB::bind_method(D_METHOD("setup", "width", "height", "format", "colorspace", "color_range", "color_transfer"), &TextureUploader::setup, DEFVAL(0));
    ClassDB::bind_method(D_METHOD("update_color_transfer", "color_transfer"), &TextureUploader::update_color_transfer);
    ClassDB::bind_method(D_METHOD("get_color_transfer_type"), &TextureUploader::get_color_transfer_type);
    ClassDB::bind_method(D_METHOD("cleanup"), &TextureUploader::cleanup);
    ClassDB::bind_method(D_METHOD("get_shader_material"), &TextureUploader::get_shader_material);
    ClassDB::bind_method(D_METHOD("perform_gpu_update"), &TextureUploader::perform_gpu_update);
    ClassDB::bind_method(D_METHOD("consume_new_frame"), &TextureUploader::consume_new_frame);
    ClassDB::bind_method(D_METHOD("supports_native_depth_capture"), &TextureUploader::supports_native_depth_capture);
    ClassDB::bind_method(D_METHOD("request_native_depth_capture", "width", "height"), &TextureUploader::request_native_depth_capture);
    ClassDB::bind_method(D_METHOD("set_native_depth_capture_crop", "crop"), &TextureUploader::set_native_depth_capture_crop);
    ClassDB::bind_method(D_METHOD("consume_native_depth_capture"), &TextureUploader::consume_native_depth_capture);
#ifdef __ANDROID__
    ClassDB::bind_method(D_METHOD("get_oes_texture_id"), &TextureUploader::get_oes_texture_id);
    ClassDB::bind_method(D_METHOD("get_oes_transform_matrix"), &TextureUploader::get_oes_transform_matrix);
    ClassDB::bind_method(D_METHOD("consume_oes_ready_fence"), &TextureUploader::consume_oes_ready_fence);
    ClassDB::bind_method(D_METHOD("set_native_direct_mode", "enabled"), &TextureUploader::set_native_direct_mode);
    ClassDB::bind_method(D_METHOD("get_native_depth_guide_texture_id"), &TextureUploader::get_native_depth_guide_texture_id);
#endif
}

void TextureUploader::set_browser_id(int id) {
    ERR_FAIL_COND_MSG(id < 0, "Browser ID must be non-negative");
    if (id == browser_id_) return;
#ifdef __ANDROID__
    ERR_FAIL_COND_MSG(browser_requested_.load() || browser_open_dispatched_.load(), "Set browser ID before starting the browser");
#endif
    browser_id_ = id;
}

void TextureUploader::start_browser_prototype(int width, int height) {
#ifdef __ANDROID__
    if (browser_requested_.exchange(true)) return;
    new_frame_available_.store(false);
    browser_open_dispatched_.store(false);
    ensure_shader_material();
    {
        std::lock_guard<std::mutex> lock(gles_surface_mutex_);
        const bool high_resolution = width == 2560 && height == 1440;
        gles_surface_width_ = high_resolution ? 2560 : 1920;
        gles_surface_height_ = high_resolution ? 1440 : 1080;
    }
    RenderingServer::get_singleton()->call_on_render_thread(callable_mp(this, &TextureUploader::_render_thread_open_browser));
#endif
}

bool TextureUploader::resize_browser_prototype(int width, int height) {
#ifdef __ANDROID__
    if (!browser_requested_.load() || !browser_open_dispatched_.load() ||
        !((width == 1920 && height == 1080) || (width == 2560 && height == 1440))) return false;
    RenderingServer *rs = RenderingServer::get_singleton();
    if (!rs) return false;
    rs->call_on_render_thread(callable_mp(this, &TextureUploader::_render_thread_resize_browser).bind(width, height));
    return true;
#else
    return false;
#endif
}

Vector2i TextureUploader::get_browser_surface_size() {
#ifdef __ANDROID__
    std::lock_guard<std::mutex> lock(gles_surface_mutex_);
    if (browser_requested_.load() && gles_surface_ready_) return Vector2i(gles_surface_width_, gles_surface_height_);
#endif
    return Vector2i();
}

void TextureUploader::close_browser_prototype() {
#ifdef __ANDROID__
    browser_requested_.store(false);
    JavaVM *vm = nullptr;
    JNIEnv *env = get_gles_jni_env(vm);
    jclass app = nightfall_get_godot_app_class();
    if (!env || !app) return;
    jmethodID method = env->GetStaticMethodID(app, "closeBrowserFor", "(I)V");
    if (method) env->CallStaticVoidMethod(app, method, browser_id_);
    if (env->ExceptionCheck()) env->ExceptionClear();
#endif
}

int TextureUploader::poll_browser_prototype() {
#ifdef __ANDROID__
    if (!browser_requested_.load()) return 0;
    if (!browser_open_dispatched_.load()) return 1;
    JavaVM *vm = nullptr;
    JNIEnv *env = get_gles_jni_env(vm);
    jclass app = nightfall_get_godot_app_class();
    if (!env || !app) return -1;
    jmethodID poll = env->GetStaticMethodID(app, "pollBrowserFor", "(I)I");
    int state = poll ? env->CallStaticIntMethod(app, poll, browser_id_) : -1;
    jmethodID frame = env->GetStaticMethodID(app, "consumeBrowserFrameFor", "(I)Z");
    bool ready = frame && env->CallStaticBooleanMethod(app, frame, browser_id_);
    if (env->ExceptionCheck()) { env->ExceptionClear(); return -1; }
    // Static pages may stop producing frames before the model finishes
    // loading. A requested capture must still sample the retained OES image
    // and poll the preceding PBO, without requiring page animation.
    if (ready || gles_depth_capture_requested_.load()) update_android_gles_external_texture();
    return state;
#else
    return -1;
#endif
}

void TextureUploader::browser_pointer(float x, float y, int action) {
#ifdef __ANDROID__
    JavaVM *vm = nullptr;
    JNIEnv *env = get_gles_jni_env(vm);
    jclass app = nightfall_get_godot_app_class();
    if (!env || !app) return;
    jmethodID method = env->GetStaticMethodID(app, "browserPointerFor", "(IFFI)V");
    if (method) env->CallStaticVoidMethod(app, method, browser_id_, x, y, action);
    if (env->ExceptionCheck()) env->ExceptionClear();
#endif
}

void TextureUploader::browser_key(int code, bool pressed, int modifiers) {
#ifdef __ANDROID__
    JavaVM *vm = nullptr;
    JNIEnv *env = get_gles_jni_env(vm);
    jclass app = nightfall_get_godot_app_class();
    if (!env || !app) return;
    jmethodID method = env->GetStaticMethodID(app, "browserKeyFor", "(IIZI)V");
    if (method) env->CallStaticVoidMethod(app, method, browser_id_, code, static_cast<jboolean>(pressed), modifiers);
    if (env->ExceptionCheck()) env->ExceptionClear();
#endif
}

bool TextureUploader::consume_new_frame() {
    return new_frame_available_.exchange(false);
}

#ifdef __ANDROID__
PackedFloat32Array TextureUploader::get_oes_transform_matrix() const {
    PackedFloat32Array out;
    out.resize(16);
    {
        std::lock_guard<std::mutex> lock(gles_surface_mutex_);
        memcpy(out.ptrw(), gles_last_transform_matrix_, sizeof(gles_last_transform_matrix_));
    }
    return out;
}

uint64_t TextureUploader::consume_oes_ready_fence() {
    std::lock_guard<std::mutex> lock(gles_surface_mutex_);
    uint64_t fence = reinterpret_cast<uint64_t>(gles_oes_ready_fence_);
    gles_oes_ready_fence_ = nullptr;
    return fence;
}
#endif
