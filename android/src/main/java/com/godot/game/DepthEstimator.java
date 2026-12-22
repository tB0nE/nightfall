package com.godot.game;

import android.content.Context;
import android.content.res.AssetFileDescriptor;
import android.os.Debug;
import android.system.ErrnoException;
import android.system.Os;
import com.godot.game.diagnostics.Log;

import org.tensorflow.lite.Interpreter;
import org.tensorflow.lite.gpu.GpuDelegate;
import org.tensorflow.lite.gpu.GpuDelegateFactory;

import java.io.FileInputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.FloatBuffer;
import java.nio.MappedByteBuffer;
import java.nio.channels.FileChannel;
import java.util.Arrays;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicReference;

public class DepthEstimator {
    private static final String TAG = "DepthEstimator";
    public static final int BACKEND_AUTO = 0;
    public static final int BACKEND_CPU = 1;
    public static final int BACKEND_GPU = 2;
    public static final int BACKEND_CAP_CPU = 1;
    public static final int BACKEND_CAP_GPU = 2;
    public static final int GPU_PRIORITY_STREAM = 0;
    public static final int GPU_PRIORITY_AI_3D = 1;
    // Qualcomm's OpenCL driver may still be executing/retiring work around
    // Interpreter/GpuDelegate.close(). The third delegate compilation in a
    // 512 -> 384 -> 320 comparison rebooted a Quest 3 even after the original
    // 750ms post-close delay. Let the final invoke settle before destruction,
    // then allow native resources to retire before compiling a differently
    // shaped graph. Restore the 2000ms post-close pause: shortening it to
    // 1200ms was followed by another headset reboot while switching models.
    private static final long GPU_MODEL_SWITCH_PRE_CLOSE_MS = 250L;
    private static final long GPU_MODEL_SWITCH_POST_CLOSE_MS = 2000L;
    // Mutable, not a constant (2026-08-28, AI 3D tab's Hz Cap control) -
    // 50ms/20Hz default unchanged, see setHzCap() below.
    private volatile long GPU_INFERENCE_INTERVAL_NS = 50_000_000L;
    private static final int OUTPUT_SIZE = 256;

    private static final String MODEL_MIDAS = "midas-midas-v2-w8a8.tflite";
    // midas-midas-v2-w8a8.tflite's actual per-tensor quantization parameters,
    // read directly from the model via ai-edge-litert's Interpreter.get_input/
    // output_details() (2026-08-18) - NOT assumed. Both the input ("image")
    // and output ("depth_estimates") tensors are UINT8, not float32:
    //   input:  scale=0.00487531116232276, zero_point=24
    //   output: scale=6.514299392700195,   zero_point=0
    // Getting either of these wrong doesn't throw - the interpreter runs
    // "successfully" and produces silently garbage output (confirmed:
    // sending raw 0..255 pixel bytes as input, and reading the output
    // ByteBuffer via asFloatBuffer() as if it were float32, both "worked"
    // with zero exceptions but produced near-black noise). The real/dequantized
    // value is (quantized - zero_point) * scale; quantizing the other
    // direction is round(real / scale) + zero_point, clamped to 0..255.
    private static final float MIDAS_INPUT_SCALE = 0.00487531116232276f;
    private static final int MIDAS_INPUT_ZERO_POINT = 24;
    private static final float MIDAS_OUTPUT_SCALE = 6.514299392700195f;
    private static final int MIDAS_OUTPUT_ZERO_POINT = 0;
    // MiDaS-small re-exported/re-calibrated at 192x192 (2026-08-20), same
    // w8a8-style full-int8 UINT8 I/O boundary as the 256px model above but
    // with its OWN independently-calibrated scale/zero_point - verified
    // directly via ai-edge-litert's Interpreter, NOT assumed to match the
    // 256px model's params (they don't: this one's input zero_point is 0,
    // not 24). A cheaper/faster comparison point against the 256px model at
    // the same architecture, offered as its own selectable option rather
    // than replacing MiDaS-256.
    private static final int MIDAS_192_INPUT_SIZE = 192;
    private static final String MODEL_MIDAS_192 = "midas-v21-small-192-int8.tflite";
    private static final float MIDAS_192_INPUT_SCALE = 0.003921568859368563f;
    private static final int MIDAS_192_INPUT_ZERO_POINT = 0;
    private static final float MIDAS_192_OUTPUT_SCALE = 5.250738620758057f;
    private static final int MIDAS_192_OUTPUT_ZERO_POINT = 0;
    // Depth Anything V2 Small, re-converted (2026-08-19/20) via onnx2tf -kt
    // input (fixes a layout-mangling bug that made every prior export
    // produce spatially incoherent output - see git history) - weight-only/
    // dynamic-range int8 (float32 I/O, quantization is internal-only), so
    // like YOLO26 these use the same plain 0..1 float32 boundary as
    // runInferenceDA always has. Two sizes: 252 (14*18, closest clean
    // ViT-S patch-size-14 multiple to a ~256px target) and 196 (14*14, the
    // closest clean multiple to a ~192px target) - DA V2's ViT backbone
    // requires input dims be multiples of 14, unlike MiDaS/YOLO's fully
    // convolutional architectures. The originally-deployed fp16 asset here
    // is GONE (2026-08-20) - it never actually loaded on this CPU path
    // ("input_type == kTfLiteFloat32 ... was not true" on every attempt),
    // so there's no working baseline being replaced, only a genuinely new
    // capability. dilateAndBlur is FALSE for both (2026-08-20, was TRUE) -
    // confirmed via direct visual comparison in the desktop test harness
    // that the old radius=6/blur=14 smoothing was destroying real fine
    // detail (individual ribbon folds, fabric texture) that's actually
    // present in DA V2's native output; the warp shader's own joint-
    // bilateral upsample (depth_upsample.gdshader) already does edge-aware
    // smoothing against the real color frame, same reasoning as MiDaS/YOLO26
    // below.
    private static final int DA_196_INPUT_SIZE = 196;
    private static final String MODEL_DA_196 = "depth-anything-v2-small-196.tflite";
    private static final int DA_252_INPUT_SIZE = 252;
    private static final String MODEL_DA_252 = "depth-anything-v2-small-252.tflite";
    // YOLO26-depth: Ultralytics' new monocular-depth export, verified via
    // direct TFLite Interpreter inspection (2026-08-18) - int8-quantized
    // BUT with float32 I/O tensors (the quantization is internal-only), so
    // unlike MiDaS these take/return plain 0..1 float32 like runInferenceDA.
    // Critically the input layout is NCHW (channel-planar: all R, then all
    // G, then all B), NOT NHWC (per-pixel interleaved) like MiDaS/DA - see
    // runInferenceYolo() for the resulting different buffer-fill algorithm.
    // Per-model, not shared - not the checkpoints' native/trained 768. Both were
    // re-exported at reduced resolution (2026-08-19) after confirming on-device
    // that 768 is far too slow to be usable on this platform (no NNAPI hardware
    // acceleration available to 3rd-party apps here - it's a pure CPU/XNNPACK
    // cost). Re-exported AGAIN (2026-08-20) using w8a32 (dynamic/weight-only
    // int8: int8 weights, float32 activations, no calibration data needed) -
    // the original static full-int8 exports (int8 weights AND activations,
    // calibrated on only 4 images) had a confirmed collapse bug (single
    // constant output) on at least one busy/high-texture photo and were
    // visibly blockier/more pixelated everywhere else; w8a32 fixes the
    // collapse and gives noticeably cleaner object boundaries, confirmed via
    // direct visual comparison in the desktop test harness. Still NCHW,
    // still float32 I/O - drop-in compatible with the exact same buffer-fill/
    // extraction code, no Java changes needed beyond the asset filenames.
    private static final int YOLO_N_256_INPUT_SIZE = 256;
    private static final int YOLO_N_320_INPUT_SIZE = 320;
    private static final int YOLO_N_384_INPUT_SIZE = 384;
    private static final String MODEL_YOLO_N_256 = "yolo26n-depth-256-w8a32.tflite";
    private static final String MODEL_YOLO_N_320 = "yolo26n-depth-320-w8a32.tflite";
    private static final String MODEL_YOLO_N_384 = "yolo26n-depth-384-w8a32.tflite";
    // Small's int8 quantization turned out fragile at 256 - real desktop-UI-
    // style low-texture content (large uniform regions: solid window
    // backgrounds, our own menu screenshot) triggered postProcess()'s
    // degenerate-input fallback (near-zero output variance -> a
    // uniform-color depth map) far more often than nano did at the same
    // resolution, even though both share the exact same architecture/stride
    // (verified via model.model.yaml - small only widens channels, same
    // downsampling stage count). 320 measurably reduces (not eliminates)
    // this - fixed 2 of 3 known-bad test images, still degenerate on the
    // worst (lowest-texture) one. Root cause is likely the export's weak
    // default int8 calibration set (depth8.yaml, only 4 images, flagged as
    // insufficient in the export log) rather than resolution per se -
    // revisit with a custom, more-representative calibration set if it's
    // ever worth reviving.
    // REMOVED FROM SELECTION (2026-08-19), not deleted - settings_controller.gd's
    // ai_3d_model_labels no longer has a YOLO26-S entry and build.sh no longer
    // bundles its asset, so model index 5 below is unreachable in practice
    // (loadInterpreter() soft-fails harmlessly on the missing asset file, same
    // pattern used for every other retired/dormant model here). Left in
    // place rather than ripped out in case the calibration fix above makes
    // it worth reviving.
    private static final int YOLO_S_INPUT_SIZE = 320;
    private static final String MODEL_YOLO_S = "yolo26s-depth-int8.tflite";

    // MiDaS v2.1-small re-exported for TFLite's GPU delegate (2026-08-19),
    // reproducing Gilleece/moonlight-android-xr's approach after confirming
    // NNAPI hardware acceleration isn't available on this platform. Genuinely
    // different from our int8 CPU MiDaS model in every way that matters here:
    // - NHWC layout (same per-pixel-interleaved fill as runInferenceDA/Midas,
    //   NOT the NCHW channel-planar fill YOLO26 needs). Plain float32 I/O
    //   (verified directly via ai-edge-litert's Interpreter) - NOT the
    //   literal fp16-I/O sibling export this originally shipped as. That
    //   fp16-I/O version failed on-device: "tensorflow/lite/kernels/conv.cc:
    //   361 input_type == kTfLiteFloat32 ... was not true, Node number 3
    //   (CONV_2D) failed to prepare" - the GPU delegate wasn't actually
    //   claiming those nodes (silently, no exception at delegate-creation
    //   time), so the un-delegated fp16-typed nodes fell through to a CPU
    //   builtin kernel that flatly rejects float16 tensors. This float32
    //   sibling (from the identical onnx2tf-lowered graph, same op
    //   composition) + GPU delegate's setPrecisionLossAllowed(true) below
    //   gets the same internal fp16-math GPU speedup without a literal
    //   fp16 I/O boundary to trip over - this is almost certainly what
    //   Gilleece/moonlight-android-xr's own "ship fp16" claim actually means
    //   (TFLite's standard weight-only fp16 quantization, which keeps
    //   float32 I/O), not the more aggressive full-fp16-tensor export
    //   onnx2tf's flatbuffer_direct backend defaults to alongside it.
    // - ImageNet mean/std normalization is baked into the graph itself (a
    //   SUB+MUL pair right after the input), unlike our other models - the
    //   Java boundary still just sends plain 0..1 pixel/255.0f, same as
    //   every other model here, no extra normalization step needed.
    // - Op composition (73 CONV_2D, 24 DEPTHWISE_CONV_2D, 5 RESIZE_BILINEAR,
    //   143 nodes total) matches Gilleece's reported clean graph exactly -
    //   converted via onnx2tf with -ofgd -kt input, NOT the naive TFLite
    //   export path (which decomposes every depthwise conv into ~17000
    //   per-channel convs, useless for the GPU delegate).
    // The GLES experiment exposes this as an Android-only option. Quest 3
    // The scheduled latest-frame worker below owns its 20Hz cadence so Godot
    // render-loop jitter cannot queue stale work or slow the inference clock.
    private static final String MODEL_MIDAS_GPU = "midas-v21-small-256-gpu.tflite";
    private static final int MIDAS_GPU_INPUT_SIZE = 256;
    // MiDaS-192-GPU (2026-08-24) - same onnx2tf -ofgd -kt input recipe as
    // the 256px model above, just re-run against the ONNX graph's input
    // resized to 192x192. MiDaS-small's Resize ops use relative scale
    // factors (not hardcoded absolute sizes), so the architecture is
    // resolution-agnostic - verified the resulting graph has the exact same
    // clean 73 CONV_2D/24 DEPTHWISE_CONV_2D/5 RESIZE_BILINEAR composition as
    // the 256px model, and confirmed non-degenerate real inference output,
    // before bundling. Same NHWC/float32-I/O/no-external-normalization
    // properties as MIDAS_GPU above - registered as a second GpuVariant
    // keyed to modelIndex 10 (MiDaS-192's CPU model index) rather than
    // duplicating runInferenceMidasGpu()/ensureMidasGpuLoaded()'s logic.
    private static final String MODEL_MIDAS_192_GPU = "midas-v21-small-192-gpu.tflite";
    private static final int MIDAS_192_GPU_INPUT_SIZE = 192;
    // YOLO26-N-384-GPU and DA-V2-196-GPU were both tried (2026-08-24/25)
    // and dropped, not silently removed - keep this history so neither gets
    // re-attempted the same way without a new angle:
    // - YOLO26-N-384-GPU: converted cleanly (NHWC, CNN-dominated graph,
    //   confirmed non-degenerate output desktop-side) but the GPU delegate
    //   failed to load on-device ("Failed to apply delegates", no specific
    //   node identified) - never diagnosed further.
    // - DA-V2-196-GPU: converted cleanly (same onnx2tf -kt input fix used
    //   for the CPU DA-V2 models) and the delegate DID load and produce
    //   real, correct depth output on-device - but only at ~2.8Hz
    //   (~350ms/inference), far below the ~15-20Hz MiDaS-GPU hits. Root
    //   cause: DA-V2's ViT backbone repeats its transformer block 12 times,
    //   each with an unsupported-op region (GELU/GATHER/BATCH_MATMUL) the
    //   GPU delegate can't claim, forcing 12 separate GPU<->CPU handoffs
    //   per inference - that synchronization cost, not compute, is what's
    //   slow. Not fixable via delegate config (GpuBackend.OPENCL vs.
    //   OPENGL doesn't change which ops are supported); would need real
    //   model surgery (replacing the unsupported ops) to be worth revisiting.

    // ZipDepth-GPU (2026-09-04) - the "real model surgery" angle from the
    // DA-V2-196-GPU note above: ZipDepth (github.com/fabiotosi92/ZipDepth,
    // ECCV 2026) is a 6.1M-param pure-CNN (RepVGG + Strip Pooling/SE/Global-
    // Context attention, no softmax/matmul/gather anywhere) distilled from
    // Depth Anything V2 Large across 14.1M images/17 domains - same "smarter"
    // depth judgment as DA-V2, none of the ViT ops that killed its GPU
    // delegate perf. Converted via tools/convert_zipdepth.py from the
    // standard checkpoint's sharper backbone/decoder weights combined with
    // the "_npu" checkpoint's unfold-free upsampling head (the standard
    // checkpoint's torch.nn.Unfold lowers poorly on mobile runtimes).
    // The export also materializes the strip/channel/global attention maps
    // before element-wise ADD/MUL: Quest 3's Adreno OpenCL delegate produced
    // a scene-independent gradient for the legal implicit-broadcast form,
    // despite claiming every op. With explicit nearest expansion, exact
    // captured-input GPU output matches desktop CPU to sub-1e-6 error. See
    // docs/guides/zipdepth-quest-gpu.md for the evidence and reproduction steps.
    // ZipDepth is a plain /32-stride CNN (no
    // ViT-patch constraint), so unlike DA-V2's odd 196/252 these land on
    // round numbers matching the MiDaS lineup exactly. Deliberately built
    // WITHOUT onnx2tf's -ofgd (--optimization_for_gpu_delegate) flag - the
    // op composition is already 100% native GPU-delegate ops with nothing
    // for -ofgd to legitimately replace, and empirically -ofgd introduces a
    // real numerical bug for this graph (verified against the onnxruntime
    // reference: with -ofgd, output diverges sharply and the depth map is
    // visibly striped/broken; without it, output matches the ONNX reference
    // to ~1e-6 max abs diff). Same NHWC/float32-I/O/no-external-
    // normalization properties as MIDAS_GPU above (ZipDepth bakes ImageNet
    // mean/std normalization into the graph itself, same as DA-V2/MiDaS).
    // Built with onnx2tf's -tb tf_converter backend (not the default
    // flatbuffer_direct) specifically for its weight-only float16
    // quantization - same fp16-weights/float32-I-O split MIDAS_GPU uses,
    // roughly halving file size vs. a naive float32 export with no
    // execution-precision difference (the GPU delegate already runs fp16
    // internally either way via setPrecisionLossAllowed(true) below).
    // TFLite's own GPU delegate compatibility analyzer
    // (tf.lite.experimental.Analyzer.analyze(..., gpu_compatibility=True))
    // confirms compatibility. The later CPU counterpart uses the exact
    // standard convex head rather than this hybrid head. Its deployable
    // quantization is w8a32: int8 weights with float32 activations and I/O.
    // A true w8a8 conversion was tested and rejected after severe output
    // collapse in desktop validation. 192/256 variants were also built and tested
    // (2026-09-04) but dropped, not silently removed - keep this history so
    // neither gets re-attempted the same way without a new angle: ZipDepth
    // was only ever trained at 384x384 (every number in its paper's
    // benchmark table is measured there), and unlike MiDaS-192 (an
    // independently trained/calibrated 192px model, not a resize of the
    // 256px one) ZipDepth has no dedicated lower-resolution training - 192/
    // 256 use 384's weights at a smaller input size outside their trained
    // distribution. MiDaS-192 also reuses its larger model's weights
    // (with separate int8 calibration), but happens to tolerate that lower
    // inference resolution much better. Confirmed via tools/model_tester/: 384 looks
    // close to DA-V2 quality; 256 trades some detail for Quest 2 OpenGL
    // compatibility. The exporter expands one grouped convolution so the
    // OpenGL delegate can run both bundled ZipDepth models.
    private static final String MODEL_ZIPDEPTH_384_STANDARD_V1_GPU = "zipdepth-base-384-standard-v1-gpu.tflite";
    private static final String MODEL_ZIPDEPTH_256_GPU = "zipdepth-base-256-gpu.tflite";
    private static final String MODEL_ZIPDEPTH_384_STANDARD_V2_GPU = "zipdepth-base-384-standard-v2-gpu.tflite";
    private static final String MODEL_ZIPDEPTH_384_STANDARD_V3_GPU = "zipdepth-base-384-standard-v3-gpu.tflite";
    private static final String MODEL_ZIPDEPTH_384_HYBRID_V2_GPU = "zipdepth-base-384-hybrid-v2-gpu.tflite";
    private static final String MODEL_ZIPDEPTH_384_DIRECT_HALF_GPU = "zipdepth-base-384-direct-half-gpu.tflite";
    private static final String MODEL_ZIPDEPTH_384_STANDARD_PACKED_GPU = "zipdepth-base-384-standard-packed-gpu.tflite";
    private static final String MODEL_ZIPDEPTH_384_STANDARD_OPTIMIZED_GPU = "zipdepth-base-384-standard-packed-conv4-reduceconv-zeropad-gpu.tflite";
    private static final String MODEL_ZIPDEPTH_384_STANDARD_EDGEPAD_GPU = "zipdepth-base-384-standard-packed-conv4-reduceconv-edgepad-gpu.tflite";
    private static final String MODEL_ZIPDEPTH_256_STANDARD_EDGEPAD_GPU = "zipdepth-base-256-standard-packed-conv4-reduceconv-edgepad-gpu.tflite";
    private static final String MODEL_ZIPDEPTH_224_STANDARD_EDGEPAD_GPU = "zipdepth-base-224-standard-packed-conv4-reduceconv-edgepad-gpu.tflite";
    private static final String MODEL_ZIPDEPTH_256_DIRECT_HALF_GPU = "zipdepth-base-256-direct-half-gpu.tflite";
    // Widescreen EdgePad-512 is the Quest 3/3S production model. The smaller
    // widescreen exports were retired after headset quality comparisons;
    // square EdgePad-256 is the Quest 2/fallback tier, 384 is a reference.
    private static final String MODEL_ZIPDEPTH_WIDE_512X288_GPU = "zipdepth-wide-512x288-edgepad-gpu.tflite";
    // CPU counterpart uses the standard checkpoint's full learned convex
    // upsampling head. The original torch.nn.Unfold is expressed as portable
    // TFLite ops. This w8a32 export keeps float32 activations and I/O while
    // quantizing weights to int8; it closely tracks the float reference without
    // the severe degradation seen when ZipDepth activations are also int8.
    private static final String MODEL_ZIPDEPTH_384_CPU = "zipdepth-base-384-cpu.tflite";
    private static final int ZIPDEPTH_384_GPU_INPUT_SIZE = 384;
    private static final int ZIPDEPTH_256_GPU_INPUT_SIZE = 256;
    // EdgePad-256's CPU twin (tools/quantize_zipdepth_cpu.py --size 256), same
    // W8A32 recipe as MODEL_ZIPDEPTH_384_CPU above - int8 weights, float32
    // activations, so it runs on XNNPACK with no GPU delegate at all. Lets AI 3D
    // run while leaving the GPU entirely free for the stream/passthrough.
    private static final String MODEL_ZIPDEPTH_256_CPU = "zipdepth-base-256-cpu.tflite";
    private static final String MODEL_ZIPDEPTH_512X288_GPU = "zipdepth-base-512x288-gpu.tflite";
    private static final String MODEL_ZIPDEPTH_672X384_GPU = "zipdepth-base-672x384-gpu.tflite";

    private Interpreter tfliteMidas;
    private Interpreter tfliteMidas192;
    private Interpreter tfliteDA196;
    private Interpreter tfliteDA252;
    private Interpreter tfliteYoloN256;
    private Interpreter tfliteYoloN320;
    private Interpreter tfliteYoloN384;
    private Interpreter tfliteYoloS;
    private Interpreter tfliteZipDepth384;
    private Interpreter tfliteZipDepth256;

    // Generic GPU-backed model slot (2026-08-24, replacing the original
    // single-model-hardcoded MiDaS-256-GPU-only fields) - one GpuVariant per
    // GPU-capable CPU model index, keyed in gpuVariants below. Each owns its
    // own Interpreter/GpuDelegate/buffers (a GpuDelegate binds to exactly
    // one Interpreter) and its own lazy-load/failure state, same semantics
    // as the original single-model fields just made per-model instead of
    // hardcoded to MiDaS-256. NHWC/float32-I/O fill (runInferenceGpu below)
    // is shared across all variants registered here - not tied to a specific
    // architecture, just to a layout (NHWC per-pixel-interleaved float32).
    // MiDaS's GPU exports and YOLO26-N-384's GPU export both happen to be
    // NHWC via the same onnx2tf recipe; a future GPU variant exported with a
    // different layout (e.g. NCHW, matching the deployed CPU YOLO26 models)
    // would need its own fill function, not a new field on this class.
    private static final class GpuVariant {
        final String label;
        final String assetFile;
        final int inputWidth;
        final int inputHeight;
        final int outputWidth;
        final int outputHeight;
        final boolean packed2x2Output;
        // Rows of padding above and below the image in the input tensor: the
        // image is captured at inputWidth x (inputHeight - 2 * padRows), its
        // top and bottom rows are repeated into the padding, and the same
        // rows are cropped from the output (outputHeight == inputHeight)
        // before post-processing, so callers only see the image's size.
        final int padRows;
        // Per-model temporal/range smoothing time constants (2026-09-04) -
        // see postProcess()'s depthTauSeconds/rangeTauSeconds comment for
        // why this needs to differ per model rather than staying global.
        // Defaults (3-arg constructor) match every model's existing,
        // MiDaS-tuned behavior exactly - only ZipDepth registers with the
        // 5-arg constructor to override them.
        final float depthTauSeconds;
        final float rangeTauSeconds;
        Interpreter interp;
        GpuDelegate delegate;
        ByteBuffer inputBuf;
        ByteBuffer outputBuf;
        boolean loadAttempted;
        // Written by the inference executor and read by the submission/UI
        // threads, so failure must become visible without relying on an
        // unrelated synchronized call.
        volatile boolean permanentlyUnavailable;
        String failureReason = "";

        GpuVariant(String label, String assetFile, int inputSize) {
            this(label, assetFile, inputSize, inputSize, DEPTH_TAU_SECONDS, RANGE_TAU_SECONDS);
        }

        GpuVariant(String label, String assetFile, int inputSize, float depthTauSeconds, float rangeTauSeconds) {
            this(label, assetFile, inputSize, inputSize, depthTauSeconds, rangeTauSeconds);
        }

        GpuVariant(String label, String assetFile, int inputWidth, int inputHeight,
                float depthTauSeconds, float rangeTauSeconds) {
            this(label, assetFile, inputWidth, inputHeight, inputWidth, inputHeight,
                    depthTauSeconds, rangeTauSeconds);
        }

        GpuVariant(String label, String assetFile, int inputWidth, int inputHeight,
                int outputWidth, int outputHeight,
                float depthTauSeconds, float rangeTauSeconds) {
            this(label, assetFile, inputWidth, inputHeight, outputWidth, outputHeight,
                    depthTauSeconds, rangeTauSeconds, false);
        }

        GpuVariant(String label, String assetFile, int inputWidth, int inputHeight,
                int outputWidth, int outputHeight,
                float depthTauSeconds, float rangeTauSeconds, boolean packed2x2Output) {
            this(label, assetFile, inputWidth, inputHeight, outputWidth, outputHeight,
                    depthTauSeconds, rangeTauSeconds, packed2x2Output, 0);
        }

        GpuVariant(String label, String assetFile, int inputWidth, int inputHeight,
                int outputWidth, int outputHeight,
                float depthTauSeconds, float rangeTauSeconds, boolean packed2x2Output, int padRows) {
            if (padRows > 0 && (outputWidth != inputWidth || outputHeight != inputHeight)) {
                throw new IllegalArgumentException(label + ": padding needs an output the size of the input");
            }
            this.label = label;
            this.assetFile = assetFile;
            this.inputWidth = inputWidth;
            this.inputHeight = inputHeight;
            this.outputWidth = outputWidth;
            this.outputHeight = outputHeight;
            this.depthTauSeconds = depthTauSeconds;
            this.rangeTauSeconds = rangeTauSeconds;
            this.packed2x2Output = packed2x2Output;
            this.padRows = padRows;
        }

        /** The image's height: the capture size, and the map's after cropping. */
        int imageHeight() {
            return inputHeight - 2 * padRows;
        }

        int mapHeight() {
            return outputHeight - 2 * padRows;
        }
    }

    // Keyed by the CPU model index this GPU variant substitutes for (see
    // switchActiveModel()'s modelIndex mapping - 3=MiDaS-256, 10=MiDaS-192).
    private final java.util.Map<Integer, GpuVariant> gpuVariants = new java.util.HashMap<>();
    // The GPU variant currently in use, or null when running a CPU model -
    // orthogonal to activeModelIndex (which stays the real requested model
    // index either way, not a fake placeholder index).
    private volatile GpuVariant activeGpuVariant;
    private Interpreter activeInterpreter;
    private ByteBuffer inputBufferMidas;
    private ByteBuffer outputBufferMidas;
    private ByteBuffer inputBufferMidas192;
    private ByteBuffer outputBufferMidas192;
    private ByteBuffer inputBufferDA196;
    private ByteBuffer outputBufferDA196;
    private ByteBuffer inputBufferDA252;
    private ByteBuffer outputBufferDA252;
    private ByteBuffer inputBufferYoloN256;
    private ByteBuffer outputBufferYoloN256;
    private ByteBuffer inputBufferYoloN320;
    private ByteBuffer outputBufferYoloN320;
    private ByteBuffer inputBufferYoloN384;
    private ByteBuffer outputBufferYoloN384;
    private ByteBuffer inputBufferYoloS;
    private ByteBuffer outputBufferYoloS;
    private ByteBuffer inputBufferZipDepth384;
    private ByteBuffer outputBufferZipDepth384;
    private ByteBuffer inputBufferZipDepth256;
    private ByteBuffer outputBufferZipDepth256;
    private volatile boolean initialized = false;
    private volatile int activeModelIndex = 0;
    private volatile int requestedModelIndex = 3;
    private volatile int requestedBackend = BACKEND_AUTO;
    private volatile int effectiveBackend = BACKEND_CPU;
    private volatile String backendStatus = "";
    private volatile int gpuPriority = GPU_PRIORITY_STREAM;
    private volatile int gpuApi = 0; // 0=Qualcomm OpenCL, 1=LiteRT OpenGL
    private volatile boolean gpuReconfigurePending = false;
    // Each change that holds frames back (gpuReconfigurePending) takes the
    // next number; only the task of the newest one lets frames through again.
    // Checking the target model instead left frames held for good when AI 3D
    // went off and back on before the off's task finished (2026-12-22).
    private int gpuHoldGeneration = 0;

    private static final class PendingFrame {
        final byte[] pixels;
        final int width;
        final int height;
        final long captureNs;

        PendingFrame(byte[] pixels, int width, int height, long captureNs) {
            this.pixels = pixels;
            this.width = width;
            this.height = height;
            this.captureNs = captureNs;
        }
    }

    private final ScheduledExecutorService executor = Executors.newSingleThreadScheduledExecutor();
    private final AtomicBoolean isInferencing = new AtomicBoolean(false);

    private volatile boolean sourceTransitionPaused;
    private final AtomicBoolean sourceTransitionDrained = new AtomicBoolean(true);
    public void beginSourceTransition() {
        sourceTransitionPaused = true;
        sourceTransitionDrained.set(false);
        latestGpuFrame.set(null);
        executor.execute(() -> sourceTransitionDrained.set(true));
    }
    public boolean isSourceTransitionIdle() {
        return sourceTransitionDrained.get() && !isInferencing.get() && !gpuReconfigurePending;
    }
    public void endSourceTransition() { sourceTransitionPaused = false; }
    private final AtomicBoolean gpuWorkerScheduled = new AtomicBoolean(false);
    private final AtomicReference<PendingFrame> latestGpuFrame = new AtomicReference<>();
    private final AtomicReference<byte[]> latestDepthMap = new AtomicReference<>();
    private final AtomicLong submittedFrames = new AtomicLong();
    private final AtomicLong droppedFrames = new AtomicLong();
    private long telemetryWindowStartNs;
    private long telemetryTotalDurationNs;
    private long telemetryTotalPrepareNs;
    private long telemetryTotalInvokeNs;
    private long telemetryTotalPostprocessNs;
    private int telemetryCompletedFrames;
    // Latest committed telemetry window's avg invoke time / completed rate
    // (2026-08-25) - mirrors exactly what recordTelemetry() below logs,
    // updated at the same point, so a GDScript status-bar readout stays in
    // sync with logcat's own "Perf:" lines rather than sampling mid-window.
    private volatile float lastInferenceInvokeMs = 0f;
    private volatile float lastInferenceHz = 0f;
    private volatile long latestDepthCaptureNs = 0L;
    private volatile long lastDepthSkippedFrames = 0L;
    private long lastGpuPrepareNs;
    private long lastGpuInvokeNs;
    private long lastGpuPostprocessNs;
    private volatile long nextDispatchNs;

    private float[] smoothedDepthFloat = null;

    private Context appContext;
    private boolean parityCaptureEnabled;
    private final java.util.Set<String> parityCapturedAssets = new java.util.HashSet<>();

    public synchronized boolean initialize(Context context) {
        if (initialized) return true;
        appContext = context.getApplicationContext();
        java.io.File external = appContext.getExternalFilesDir(null);
        java.io.File marker = external == null ? null : new java.io.File(external, "depth_capture_once");
        parityCaptureEnabled = marker != null && marker.exists();
        if (parityCaptureEnabled) {
            if (!marker.delete()) Log.w(TAG, "Could not remove depth capture marker");
            Log.i(TAG, "Opt-in depth parity capture enabled: one frame per GPU model");
        }
        applyGpuPriorityEnvironment(gpuPriority);

        try {
            // midas-midas-v2-w8a8.tflite ("w8a8" = 8-bit weights AND
            // activations) takes a quantized UINT8 input tensor (raw
            // 0..255 pixel bytes, no normalization) - NOT float32. Sending
            // float32 here throws "Cannot copy to a TensorFlowLite tensor
            // (image) with 196608 bytes from a Java Buffer with 786432
            // bytes" (exactly 4x, the float32/uint8 ratio) on EVERY
            // inference call, deterministically - confirmed via full-session
            // log analysis (2026-08-18): 0 successes out of hundreds of
            // calls, regardless of what other models had run before. Caught
            // by submitFrame()'s try/catch, logged as "Async inference
            // failed" but easy to miss next to the similarly-worded per-call
            // "Inference: Xms" duration log that still prints from the
            // finally block regardless of success. Only affects this w8a8
            // model - the DA/YOLO buffers (genuinely different, float32
            // models) are untouched.
            inputBufferMidas = ByteBuffer.allocateDirect(1 * OUTPUT_SIZE * OUTPUT_SIZE * 3)
                    .order(ByteOrder.nativeOrder());
            // Output tensor ("depth_estimates") is ALSO quantized UINT8, not
            // float32 - see MIDAS_OUTPUT_SCALE/ZERO_POINT above. 1 byte/pixel,
            // not 4.
            outputBufferMidas = ByteBuffer.allocateDirect(1 * OUTPUT_SIZE * OUTPUT_SIZE * 1)
                    .order(ByteOrder.nativeOrder());

            inputBufferMidas192 = ByteBuffer.allocateDirect(1 * MIDAS_192_INPUT_SIZE * MIDAS_192_INPUT_SIZE * 3)
                    .order(ByteOrder.nativeOrder());
            outputBufferMidas192 = ByteBuffer.allocateDirect(1 * MIDAS_192_INPUT_SIZE * MIDAS_192_INPUT_SIZE * 1)
                    .order(ByteOrder.nativeOrder());

            inputBufferDA196 = ByteBuffer.allocateDirect(1 * DA_196_INPUT_SIZE * DA_196_INPUT_SIZE * 3 * 4)
                    .order(ByteOrder.nativeOrder());
            outputBufferDA196 = ByteBuffer.allocateDirect(1 * DA_196_INPUT_SIZE * DA_196_INPUT_SIZE * 1 * 4)
                    .order(ByteOrder.nativeOrder());
            inputBufferDA252 = ByteBuffer.allocateDirect(1 * DA_252_INPUT_SIZE * DA_252_INPUT_SIZE * 3 * 4)
                    .order(ByteOrder.nativeOrder());
            outputBufferDA252 = ByteBuffer.allocateDirect(1 * DA_252_INPUT_SIZE * DA_252_INPUT_SIZE * 1 * 4)
                    .order(ByteOrder.nativeOrder());

            inputBufferYoloN256 = ByteBuffer.allocateDirect(1 * YOLO_N_256_INPUT_SIZE * YOLO_N_256_INPUT_SIZE * 3 * 4)
                    .order(ByteOrder.nativeOrder());
            outputBufferYoloN256 = ByteBuffer.allocateDirect(1 * YOLO_N_256_INPUT_SIZE * YOLO_N_256_INPUT_SIZE * 1 * 4)
                    .order(ByteOrder.nativeOrder());
            inputBufferYoloN320 = ByteBuffer.allocateDirect(1 * YOLO_N_320_INPUT_SIZE * YOLO_N_320_INPUT_SIZE * 3 * 4)
                    .order(ByteOrder.nativeOrder());
            outputBufferYoloN320 = ByteBuffer.allocateDirect(1 * YOLO_N_320_INPUT_SIZE * YOLO_N_320_INPUT_SIZE * 1 * 4)
                    .order(ByteOrder.nativeOrder());
            inputBufferYoloN384 = ByteBuffer.allocateDirect(1 * YOLO_N_384_INPUT_SIZE * YOLO_N_384_INPUT_SIZE * 3 * 4)
                    .order(ByteOrder.nativeOrder());
            outputBufferYoloN384 = ByteBuffer.allocateDirect(1 * YOLO_N_384_INPUT_SIZE * YOLO_N_384_INPUT_SIZE * 1 * 4)
                    .order(ByteOrder.nativeOrder());
            inputBufferYoloS = ByteBuffer.allocateDirect(1 * YOLO_S_INPUT_SIZE * YOLO_S_INPUT_SIZE * 3 * 4)
                    .order(ByteOrder.nativeOrder());
            outputBufferYoloS = ByteBuffer.allocateDirect(1 * YOLO_S_INPUT_SIZE * YOLO_S_INPUT_SIZE * 1 * 4)
                    .order(ByteOrder.nativeOrder());
            inputBufferZipDepth384 = ByteBuffer.allocateDirect(
                    ZIPDEPTH_384_GPU_INPUT_SIZE * ZIPDEPTH_384_GPU_INPUT_SIZE * 3 * 4)
                    .order(ByteOrder.nativeOrder());
            outputBufferZipDepth384 = ByteBuffer.allocateDirect(
                    ZIPDEPTH_384_GPU_INPUT_SIZE * ZIPDEPTH_384_GPU_INPUT_SIZE * 4)
                    .order(ByteOrder.nativeOrder());
            inputBufferZipDepth256 = ByteBuffer.allocateDirect(
                    ZIPDEPTH_256_GPU_INPUT_SIZE * ZIPDEPTH_256_GPU_INPUT_SIZE * 3 * 4)
                    .order(ByteOrder.nativeOrder());
            outputBufferZipDepth256 = ByteBuffer.allocateDirect(
                    ZIPDEPTH_256_GPU_INPUT_SIZE * ZIPDEPTH_256_GPU_INPUT_SIZE * 4)
                    .order(ByteOrder.nativeOrder());

            // Unlike every model below, this was never wrapped in its own
            // try/catch - it was always bundled, so a missing file here used
            // to be an actual bug worth crashing loudly on. Now that
            // Android's build deliberately drops it (2026-09-07, see
            // build.sh's nightfallAssets comment / settings_controller.gd's
            // ai3d_options_locked()), an uncaught exception here would abort
            // this whole init function before it ever reaches ZipDepth-384-
            // GPU's own gpuVariants registration further down - silently
            // breaking AI-3D entirely rather than just this one model.
            try {
                tfliteMidas = loadInterpreter(MODEL_MIDAS);
                Log.i(TAG, "MiDaS model loaded");
            } catch (Exception e) {
                Log.w(TAG, "MiDaS model not available", e);
                tfliteMidas = null;
            }

            try {
                tfliteMidas192 = loadInterpreter(MODEL_MIDAS_192);
                Log.i(TAG, "MiDaS-192 model loaded");
            } catch (Exception e) {
                Log.w(TAG, "MiDaS-192 model not available", e);
                tfliteMidas192 = null;
            }

            try {
                tfliteDA196 = loadInterpreter(MODEL_DA_196);
                Log.i(TAG, "Depth Anything V2-196 model loaded");
            } catch (Exception e) {
                Log.w(TAG, "Depth Anything V2-196 model not available", e);
                tfliteDA196 = null;
            }

            try {
                tfliteDA252 = loadInterpreter(MODEL_DA_252);
                Log.i(TAG, "Depth Anything V2-252 model loaded");
            } catch (Exception e) {
                Log.w(TAG, "Depth Anything V2-252 model not available", e);
                tfliteDA252 = null;
            }

            try {
                tfliteYoloN256 = loadInterpreter(MODEL_YOLO_N_256);
                Log.i(TAG, "YOLO26-depth nano-256 model loaded");
            } catch (Exception e) {
                Log.w(TAG, "YOLO26-depth nano-256 model not available", e);
                tfliteYoloN256 = null;
            }

            try {
                tfliteYoloN320 = loadInterpreter(MODEL_YOLO_N_320);
                Log.i(TAG, "YOLO26-depth nano-320 model loaded");
            } catch (Exception e) {
                Log.w(TAG, "YOLO26-depth nano-320 model not available", e);
                tfliteYoloN320 = null;
            }

            try {
                tfliteYoloN384 = loadInterpreter(MODEL_YOLO_N_384);
                Log.i(TAG, "YOLO26-depth nano-384 model loaded");
            } catch (Exception e) {
                Log.w(TAG, "YOLO26-depth nano-384 model not available", e);
                tfliteYoloN384 = null;
            }

            try {
                tfliteYoloS = loadInterpreter(MODEL_YOLO_S);
                Log.i(TAG, "YOLO26-depth small model loaded");
            } catch (Exception e) {
                Log.w(TAG, "YOLO26-depth small model not available", e);
                tfliteYoloS = null;
            }

            try {
                tfliteZipDepth384 = loadCpuInterpreter(MODEL_ZIPDEPTH_384_CPU);
                Log.i(TAG, "ZipDepth-384 full-head CPU model loaded");
            } catch (Exception e) {
                Log.w(TAG, "ZipDepth-384 full-head CPU model not available", e);
                tfliteZipDepth384 = null;
            }

            try {
                tfliteZipDepth256 = loadCpuInterpreter(MODEL_ZIPDEPTH_256_CPU);
                Log.i(TAG, "ZipDepth-256 full-head CPU model loaded");
            } catch (Exception e) {
                Log.w(TAG, "ZipDepth-256 full-head CPU model not available", e);
                tfliteZipDepth256 = null;
            }

            // GPU variants are lazy-loaded on first actual use (see
            // ensureGpuVariantLoaded()), not eagerly here - just registering
            // the slot/asset-filename/input-size, same as the original
            // single-model MiDaS-256-GPU deferred-load pattern.
            gpuVariants.put(3, new GpuVariant("MiDaS-256-GPU", MODEL_MIDAS_GPU, MIDAS_GPU_INPUT_SIZE));
            gpuVariants.put(10, new GpuVariant("MiDaS-192-GPU", MODEL_MIDAS_192_GPU, MIDAS_192_GPU_INPUT_SIZE));
            // ZipDepth-384 has a full-standard-head CPU counterpart;
            // rectangular experiments remain GPU-only for now.
            // Short tau pair (2026-09-04, see GpuVariant's own comment):
            // ZipDepth is clean and deterministic enough that MiDaS's ~0.16s
            // depth tau just reads as lag/motion-blur rather than hiding any
            // real per-frame noise. 0.02s still damps single-frame flicker
            // (alpha_eff ~0.92 at the 20Hz submit cadence) without the
            // multi-frame smear; range tau shortened proportionally so the
            // contrast-stretch bounds track the now-fast-updating values
            // instead of dragging behind them.
            gpuVariants.put(14, new GpuVariant("ZipDepth-384-Standard-v1-GPU", MODEL_ZIPDEPTH_384_STANDARD_V1_GPU, ZIPDEPTH_384_GPU_INPUT_SIZE,
                    0.02f, 0.1f));
            gpuVariants.put(18, new GpuVariant("ZipDepth-256-GPU", MODEL_ZIPDEPTH_256_GPU, ZIPDEPTH_256_GPU_INPUT_SIZE,
                    0.02f, 0.1f));
            gpuVariants.put(19, new GpuVariant("ZipDepth-384-Standard-v2-GPU", MODEL_ZIPDEPTH_384_STANDARD_V2_GPU, ZIPDEPTH_384_GPU_INPUT_SIZE,
                    0.02f, 0.1f));
            gpuVariants.put(21, new GpuVariant("ZipDepth-384-Standard-v3-GPU", MODEL_ZIPDEPTH_384_STANDARD_V3_GPU, ZIPDEPTH_384_GPU_INPUT_SIZE,
                    0.02f, 0.1f));
            gpuVariants.put(20, new GpuVariant("ZipDepth-384-Hybrid-v2-GPU", MODEL_ZIPDEPTH_384_HYBRID_V2_GPU, ZIPDEPTH_384_GPU_INPUT_SIZE,
                    0.02f, 0.1f));
            gpuVariants.put(22, new GpuVariant("ZipDepth-384-Direct-192-GPU", MODEL_ZIPDEPTH_384_DIRECT_HALF_GPU,
                    384, 384, 192, 192, 0.02f, 0.1f));
            // Exact Standard-v1 reconstruction values before DEPTH_TO_SPACE.
            // LiteRT splits that otherwise-trivial final layout operation
            // across GPU and CPU partitions on Adreno. Interleave the four
            // learned 2x2 subpixels while extracting the output instead.
            gpuVariants.put(23, new GpuVariant("ZipDepth-384-Standard-Packed-GPU",
                    MODEL_ZIPDEPTH_384_STANDARD_PACKED_GPU,
                    384, 384, 384, 384, ZIPDEPTH_DEPTH_TAU_SECONDS,
                    ZIPDEPTH_RANGE_TAU_SECONDS, true));
            // Mathematically identical to Standard-Packed, but stores the
            // learned mask channels in subpixel-major order and evaluates
            // four ordinary NHWC 9-channel softmaxes. The ZeroPad variant
            // keeps the complete graph on the GPU. It remains experimental:
            // initializing it while a stream connects has caused a headset
            // reboot, while selecting it after the stream settles works.
            gpuVariants.put(24, new GpuVariant("ZipDepth-384-Standard-Optimized-GPU",
                    MODEL_ZIPDEPTH_384_STANDARD_OPTIMIZED_GPU,
                    384, 384, 384, 384, 0.02f, 0.1f, true));
            // Current widescreen production family. The exact square models
            // shipped in v0.7.11 remain at 30 (reference) and 26 (Quest 2).
            // Auto selects 25/OpenCL on Quest 3, 26/OpenGL on Quest 2.
            gpuVariants.put(25, new GpuVariant("ZipDepth-Wide-512x288-EdgePad-GPU",
                    MODEL_ZIPDEPTH_WIDE_512X288_GPU,
                    512, 288, 512, 288, ZIPDEPTH_DEPTH_TAU_SECONDS,
                    ZIPDEPTH_RANGE_TAU_SECONDS, true));
            gpuVariants.put(30, new GpuVariant("ZipDepth-384-Standard-EdgePad-v0.7.11-GPU",
                    MODEL_ZIPDEPTH_384_STANDARD_EDGEPAD_GPU,
                    384, 384, 384, 384, ZIPDEPTH_DEPTH_TAU_SECONDS,
                    ZIPDEPTH_RANGE_TAU_SECONDS, true));
            gpuVariants.put(26, new GpuVariant("ZipDepth-256-Standard-EdgePad-v0.7.11-GPU",
                    MODEL_ZIPDEPTH_256_STANDARD_EDGEPAD_GPU,
                    256, 256, 256, 256, ZIPDEPTH_DEPTH_TAU_SECONDS,
                    ZIPDEPTH_RANGE_TAU_SECONDS, true));
            gpuVariants.put(27, new GpuVariant("ZipDepth-256-Direct-128-GPU",
                    MODEL_ZIPDEPTH_256_DIRECT_HALF_GPU,
                    256, 256, 128, 128, 0.02f, 0.1f));
            gpuVariants.put(15, new GpuVariant("EdgePad-512x288-Experimental-GPU",
                    MODEL_ZIPDEPTH_512X288_GPU,
                    512, 288, 512, 288, 0.02f, 0.1f, true));
            gpuVariants.put(16, new GpuVariant("ZipDepth-672x384-GPU", MODEL_ZIPDEPTH_672X384_GPU, 672, 384,
                    0.02f, 0.1f));

            activeInterpreter = tfliteMidas;
            activeModelIndex = 3;
            initialized = true;
            Log.i(TAG, "Initialized successfully (MiDaS=" + (tfliteMidas != null) + ", MiDaS192=" + (tfliteMidas192 != null)
                    + ", DA196=" + (tfliteDA196 != null) + ", DA252=" + (tfliteDA252 != null)
                    + ", YoloN256=" + (tfliteYoloN256 != null) + ", YoloN320=" + (tfliteYoloN320 != null)
                    + ", YoloN384=" + (tfliteYoloN384 != null) + ", YoloS=" + (tfliteYoloS != null)
                    + ", ZipDepth384CPU=" + (tfliteZipDepth384 != null)
                    + ", ZipDepth256CPU=" + (tfliteZipDepth256 != null) + ")");
            return true;
        } catch (Exception e) {
            Log.e(TAG, "Failed to initialize", e);
            return false;
        }
    }

    private Interpreter loadInterpreter(String modelFile) throws IOException {
        MappedByteBuffer buffer = loadModelFile(modelFile);
        try {
            Interpreter.Options opts = new Interpreter.Options();
            opts.setUseNNAPI(true);
            opts.setNumThreads(4);
            Interpreter interp = new Interpreter(buffer, opts);
            Log.i(TAG, modelFile + " loaded with NNAPI");
            return interp;
        } catch (Exception e) {
            Log.w(TAG, "NNAPI failed for " + modelFile + ", falling back to CPU", e);
            Interpreter.Options opts = new Interpreter.Options();
            opts.setNumThreads(4);
            return new Interpreter(buffer, opts);
        }
    }

    private Interpreter loadCpuInterpreter(String modelFile) throws IOException {
        MappedByteBuffer buffer = loadModelFile(modelFile);
        Interpreter.Options opts = new Interpreter.Options();
        opts.setUseNNAPI(false);
        opts.setUseXNNPACK(true);
        opts.setNumThreads(4);
        return new Interpreter(buffer, opts);
    }

    public void setActiveModel(int modelIndex) {
        configureDepth(modelIndex, BACKEND_CPU);
    }

    public int getBackendCapabilities(int modelIndex) {
        int capabilities = BACKEND_CAP_CPU;
        GpuVariant v = gpuVariants.get(modelIndex);
        if (v != null && !v.permanentlyUnavailable) {
            capabilities |= BACKEND_CAP_GPU;
        }
        return capabilities;
    }

    public int getEffectiveBackend() {
        return effectiveBackend;
    }

    public String getBackendStatus() {
        return backendStatus;
    }

    public float getLastInferenceMs() {
        return lastInferenceInvokeMs;
    }

    public float getLastInferenceHz() {
        return lastInferenceHz;
    }

    private void applyGpuPriorityEnvironment(int priority) {
        String value = priority == GPU_PRIORITY_AI_3D ? "default" : "stream";
        try {
            // Process-local environment shared with LiteRT's native JNI
            // library. The patched CreateCLContext() reads this immediately
            // before creating its Qualcomm OpenCL context.
            Os.setenv("NIGHTFALL_LITERT_GPU_PRIORITY", value, true);
        } catch (ErrnoException e) {
            Log.e(TAG, "Failed to set GPU priority environment", e);
        }
    }

    public void setGpuPriority(int priority) {
        final int selected = priority == GPU_PRIORITY_AI_3D
                ? GPU_PRIORITY_AI_3D : GPU_PRIORITY_STREAM;
        synchronized (this) {
            applyGpuPriorityEnvironment(selected);
            if (gpuPriority == selected) {
                Log.i(TAG, "GPU priority already " + gpuPriorityName(selected));
                return;
            }
            gpuPriority = selected;
            boolean hasCreatedOrAttemptedDelegate = false;
            for (GpuVariant variant : gpuVariants.values()) {
                if (variant.loadAttempted || variant.interp != null || variant.delegate != null) {
                    hasCreatedOrAttemptedDelegate = true;
                    break;
                }
            }
            if (!hasCreatedOrAttemptedDelegate) {
                // No OpenCL context exists yet, so the next lazy GPU load can
                // simply consume the new environment value without a reset.
                Log.i(TAG, "GPU priority changed to " + gpuPriorityName(selected)
                        + "; it will apply when the delegate first loads");
                return;
            }
            gpuReconfigurePending = true;
            gpuHoldGeneration++;
            // Stop producers from scheduling more work against the old
            // delegate. Any already-running job completes before the reset
            // task because the executor has only one worker.
            activeGpuVariant = null;
            latestGpuFrame.set(null);
            nextDispatchNs = 0;
        }
        final int priorityHold;
        synchronized (this) { priorityHold = gpuHoldGeneration; }

        executor.execute(() -> {
            synchronized (DepthEstimator.this) {
                for (GpuVariant variant : gpuVariants.values()) {
                    releaseGpuVariant(variant);
                }

                int modelIndex = normalizeModelIndex(requestedModelIndex);
                GpuVariant requestedVariant = gpuVariants.get(modelIndex);
                boolean useGpu = requestedBackend != BACKEND_CPU
                        && requestedVariant != null
                        && !requestedVariant.permanentlyUnavailable;
                activeInterpreter = cpuInterpreterFor(modelIndex);
                activeModelIndex = modelIndex;
                activeGpuVariant = useGpu ? requestedVariant : null;
                effectiveBackend = useGpu ? BACKEND_GPU : BACKEND_CPU;
                backendStatus = "";
                smoothedDepthFloat = null;
                rangeValid = false;
                lastPostProcessTimeNs = 0;
                if (gpuHoldGeneration == priorityHold) gpuReconfigurePending = false;
                Log.i(TAG, "GPU priority changed to " + gpuPriorityName(selected)
                        + "; delegate will reload on the next AI-3D frame");
            }
        });
    }

    public int getGpuApi() {
        return gpuApi;
    }

    public void setGpuApi(int api) {
        if (api != 0 && api != 1) return;
        synchronized (this) {
            if (gpuApi == api) return;
            gpuApi = api;
            gpuReconfigurePending = true;
            gpuHoldGeneration++;
            activeGpuVariant = null;
            latestGpuFrame.set(null);
            latestDepthMap.set(null);
            nextDispatchNs = 0;
        }
        final int apiHold;
        synchronized (this) { apiHold = gpuHoldGeneration; }
        // All interpreter/delegate operations remain on the one inference
        // thread. A queued inference finishes before this reset executes.
        executor.execute(() -> {
            synchronized (DepthEstimator.this) {
                for (GpuVariant variant : gpuVariants.values()) releaseGpuVariant(variant);
                int modelIndex = normalizeModelIndex(requestedModelIndex);
                GpuVariant variant = gpuVariants.get(modelIndex);
                activeModelIndex = modelIndex;
                activeGpuVariant = requestedBackend != BACKEND_CPU ? variant : null;
                effectiveBackend = activeGpuVariant != null ? BACKEND_GPU : BACKEND_CPU;
                backendStatus = "";
                smoothedDepthFloat = null;
                rangeValid = false;
                lastPostProcessTimeNs = 0;
                telemetryWindowStartNs = 0;
                if (gpuHoldGeneration == apiHold) gpuReconfigurePending = false;
                Log.i(TAG, "Depth GPU API switched in-app to " + (gpuApi == 0 ? "OpenCL" : "OpenGL"));
            }
        });
    }

    private static String gpuPriorityName(int priority) {
        return priority == GPU_PRIORITY_AI_3D ? "AI 3D" : "Stream";
    }

    private static void releaseGpuVariant(GpuVariant variant) {
        // Must run on the inference executor: LiteRT GPU delegates are bound
        // to the thread on which they were created and invoked.
        if (variant.interp != null) {
            variant.interp.close();
            variant.interp = null;
        }
        if (variant.delegate != null) {
            variant.delegate.close();
            variant.delegate = null;
        }
        variant.inputBuf = null;
        variant.outputBuf = null;
        variant.loadAttempted = false;
        variant.permanentlyUnavailable = false;
        variant.failureReason = "";
    }

    private static String processMemorySummary() {
        Runtime runtime = Runtime.getRuntime();
        long mib = 1024L * 1024L;
        return String.format(java.util.Locale.US,
                "java=%dMiB native=%dMiB",
                (runtime.totalMemory() - runtime.freeMemory()) / mib,
                Debug.getNativeHeapAllocatedSize() / mib);
    }

    private static void sleepForGpuSwitch(long delayMs) {
        try {
            Thread.sleep(delayMs);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    private void markGpuVariantUnavailable(GpuVariant variant) {
        String reason = variant.failureReason.isEmpty()
                ? "GPU delegate initialization failed"
                : variant.failureReason;
        variant.permanentlyUnavailable = true;
        variant.failureReason = reason;
        backendStatus = reason + " - AI-3D depth stopped (not falling back to CPU)";
        Log.e(TAG, reason + "; AI-3D depth stopped for this session, not falling back to CPU");
    }

    // AI 3D tab's Hz Cap control (2026-08-28) - re-targets the GPU
    // inference loop's own clock (see GPU_INFERENCE_INTERVAL_NS above).
    // Silently ignored for hz <= 0 rather than throwing - callers (see
    // DepthBridge::set_depth_hz_cap()) already clamp to a fixed value set,
    // but this stays defensive at the boundary regardless.
    public synchronized void setHzCap(int hz) {
        if (hz > 0) {
            GPU_INFERENCE_INTERVAL_NS = 1_000_000_000L / hz;
        }
    }

    public synchronized void configureDepth(int modelIndex, int backend) {
        if (!initialized) return;
        requestedModelIndex = modelIndex;
        requestedBackend = backend >= BACKEND_AUTO && backend <= BACKEND_GPU ? backend : BACKEND_AUTO;

        // 2026-08-30: gpuVariantExists (does this model have a GPU variant AT
        // ALL) is deliberately separate from getBackendCapabilities()'s old
        // gpuSupported check (which folded "no variant was ever built" and
        // "variant exists but failed at runtime" into the same CPU
        // substitution) - a model with no GPU variant is a real capability
        // constraint (CPU is the only option that ever existed), but a
        // variant that failed at runtime should NOT silently switch to CPU
        // (see runScheduledGpuInference()'s "fail visibly" comment) - useGpu
        // stays true for a permanently-failed variant so submitFrame() keeps
        // routing into the (already-failed, no-retry) GPU path instead of
        // quietly running CPU under a still-"GPU" label.
        GpuVariant requestedVariant = gpuVariants.get(modelIndex);
        boolean gpuVariantExists = requestedVariant != null;
        boolean useGpu = requestedBackend != BACKEND_CPU && gpuVariantExists;
        effectiveBackend = useGpu ? BACKEND_GPU : BACKEND_CPU;
        if (requestedBackend == BACKEND_GPU && !gpuVariantExists) {
            backendStatus = "GPU depth is unavailable for this model; using CPU";
        } else if (requestedBackend == BACKEND_GPU && requestedVariant.permanentlyUnavailable) {
            backendStatus = requestedVariant.failureReason.isEmpty()
                    ? "GPU delegate initialization failed - AI-3D depth stopped (not falling back to CPU)"
                    : requestedVariant.failureReason;
        } else {
            backendStatus = "";
        }

        switchActiveModel(modelIndex, useGpu);
        // Deliberately do not load the GPU delegate here. configureDepth() is
        // also called while persisted settings are restored at app startup.
        // The first submitted AI-3D stream frame reaches
        // runScheduledGpuInference(), which lazily loads ZipDepth there.
        Log.i(TAG, "Depth configured: model=" + modelNameFor(modelIndex)
                + " requested=" + backendName(requestedBackend)
                + " effective=" + backendName(effectiveBackend)
                + (useGpu ? " gpuApi=" + (gpuApi == 0 ? "OpenCL" : "OpenGL") : "")
                + (backendStatus.isEmpty() ? "" : " status=" + backendStatus));
    }

    private static String backendName(int backend) {
        switch (backend) {
            case BACKEND_GPU: return "GPU";
            case BACKEND_CPU: return "CPU";
            default: return "Auto";
        }
    }

    // Pure lookup, no side effects - shared by switchActiveModel() and the
    // GPU-failure fallback in runScheduledGpuInference() (which can't call
    // switchActiveModel() directly - it busy-waits on isInferencing, which
    // is already held by the very inference worker that would be calling it,
    // a guaranteed deadlock). normalizeModelIndex() mirrors the same
    // "unrecognized index folds into MiDaS-256" rule.
    private Interpreter cpuInterpreterFor(int modelIndex) {
        if (modelIndex == 1 && tfliteDA252 != null) return tfliteDA252;
        if (modelIndex == 4 && tfliteYoloN384 != null) return tfliteYoloN384;
        if (modelIndex == 5 && tfliteYoloS != null) return tfliteYoloS;
        if (modelIndex == 7 && tfliteYoloN256 != null) return tfliteYoloN256;
        if (modelIndex == 8 && tfliteYoloN320 != null) return tfliteYoloN320;
        if (modelIndex == 10 && tfliteMidas192 != null) return tfliteMidas192;
        if (modelIndex == 11 && tfliteDA196 != null) return tfliteDA196;
        if (modelIndex == 14 && tfliteZipDepth384 != null) return tfliteZipDepth384;
        if (modelIndex == 29 && tfliteZipDepth256 != null) return tfliteZipDepth256;
        return tfliteMidas;
    }

    private static int normalizeModelIndex(int modelIndex) {
        // Defensive compatibility for callers retaining the retired 320 ID.
        if (modelIndex == 28) return 26;
        switch (modelIndex) {
            case 1: case 4: case 5: case 7: case 8: case 10: case 11: case 14: case 15: case 16: case 18: case 19: case 20: case 21: case 22: case 23: case 24: case 25: case 26: case 27: case 28: case 29: case 30:
                return modelIndex;
            default:
                // MiDaS-Std and MiDaS-Fast (see settings_controller.gd) share
                // one interpreter - the separate "crude warp" MiDaS instance
                // that used to live at index 0 is gone, so fold any other/
                // unrecognized index into this one too rather than requiring
                // index 3 exactly.
                return 3;
        }
    }

    private void switchActiveModel(int modelIndex, boolean useGpu) {
        if (!initialized) return;
        modelIndex = normalizeModelIndex(modelIndex);
        Interpreter target = cpuInterpreterFor(modelIndex);
        // The requested GPU variant (if any). Its delegate is created lazily
        // by the first submitted AI-3D frame; activeInterpreter remains
        // strictly the CPU fallback/selection and may legitimately be null
        // in the GPU-only APK.
        GpuVariant variant = useGpu ? gpuVariants.get(modelIndex) : null;
        if (activeModelIndex != modelIndex || activeGpuVariant != variant) {
            while (isInferencing.get()) {
                Thread.yield();
            }
            GpuVariant previousVariant = activeGpuVariant;
            boolean needsGpuQuiescence = previousVariant != null && previousVariant != variant;
            if (needsGpuQuiescence) {
                // submitFrame() rejects new work while the executor drains,
                // closes the old delegate, and lets OpenCL retire resources.
                gpuReconfigurePending = true;
                gpuHoldGeneration++;
            }
            final int switchHold = gpuHoldGeneration;
            latestGpuFrame.set(null);
            nextDispatchNs = 0;
            smoothedDepthFloat = null;
            rangeValid = false;
            lastPostProcessTimeNs = 0;
            activeInterpreter = target;
            activeModelIndex = modelIndex;
            activeGpuVariant = variant;
            String modelName = modelNameFor(modelIndex) + (variant != null ? " (GPU)" : "");
            Log.i(TAG, "Switched to model " + modelName);
            // The previous model's GPU delegate/interpreter was never being
            // released on a plain model switch - only setGpuPriority()'s
            // full reset did this. Every GPU model ever selected in a
            // session stayed resident (its own live OpenCL context, compiled
            // kernels, GPU memory for weights/activations) even though only
            // activeGpuVariant's is ever invoked, degrading the ACTIVE
            // model's throughput to a fraction of its solo speed as more
            // dormant contexts piled up (reported 2026-09-04: fine on a cold
            // start with one model, 2-3x slower after switching between
            // models). Must run on the inference executor - GPU delegates
            // are bound to the thread that created/invoked them, same as
            // releaseGpuVariant()'s other call site in setGpuPriority().
            if (previousVariant != null && previousVariant != variant) {
                GpuVariant targetVariant = variant;
                executor.execute(() -> {
                    // interp.run() has returned and frame submission is
                    // blocked, but Qualcomm may still be retiring commands
                    // internally. Do not destroy the context immediately at
                    // the invocation boundary.
                    sleepForGpuSwitch(GPU_MODEL_SWITCH_PRE_CLOSE_MS);
                    synchronized (DepthEstimator.this) {
                        if (previousVariant != activeGpuVariant) {
                            Log.i(TAG, "Closing previous GPU model before switch: "
                                    + previousVariant.label + " (" + processMemorySummary() + ")");
                            releaseGpuVariant(previousVariant);
                        }
                    }
                    // DirectByteBuffers and mapped model buffers are reclaimed
                    // by cleaners rather than close(). Request collection now,
                    // while inference is intentionally paused, so the next
                    // delegate is not compiled on top of stale native memory.
                    System.gc();
                    System.runFinalization();
                    sleepForGpuSwitch(GPU_MODEL_SWITCH_POST_CLOSE_MS);
                    synchronized (DepthEstimator.this) {
                        // A newer model/API/priority change may have queued
                        // another transition; only the newest reopens frame
                        // submission. A switch back to a GPU model doesn't
                        // queue one (nothing to close), so this one must.
                        if (gpuHoldGeneration == switchHold) {
                            gpuReconfigurePending = false;
                            Log.i(TAG, "GPU model switch quiescence complete: "
                                    + (targetVariant != null ? targetVariant.label : "CPU model") + " (" + processMemorySummary() + ")");
                        }
                    }
                });
            }
        }
    }

    private static String modelNameFor(int modelIndex) {
        switch (modelIndex) {
            case 1: return "Depth Anything V2-252";
            case 4: return "YOLO26-Depth-N-384";
            case 5: return "YOLO26-Depth-S";
            case 7: return "YOLO26-Depth-N-256";
            case 8: return "YOLO26-Depth-N-320";
            case 10: return "MiDaS-192";
            case 11: return "Depth Anything V2-196";
            case 14: return "ZipDepth-384-Standard-v1";
            case 18: return "ZipDepth-256";
            case 19: return "ZipDepth-384-Standard-v2";
            case 20: return "ZipDepth-384-Hybrid-v2";
            case 21: return "ZipDepth-384-Standard-v3";
            case 22: return "ZipDepth-384-Direct-192";
            case 23: return "ZipDepth-384-Standard-Packed";
            case 24: return "ZipDepth-384-Standard-Optimized";
            case 25: return "ZipDepth-Wide-512x288-EdgePad";
            case 26: return "ZipDepth-256-Standard-EdgePad-v0.7.11";
            case 27: return "ZipDepth-256-Direct-128";
            case 28: return "ZipDepth-Wide-320x180-EdgePad";
            case 29: return "ZipDepth-256-Standard-EdgePad-CPU";
            case 30: return "ZipDepth-384-Standard-EdgePad-v0.7.11";
            case 15: return "EdgePad-512x288-Experimental";
            case 16: return "ZipDepth-672x384";
            default: return "MiDaS-256";
        }
    }

    public int getActiveModel() {
        return activeModelIndex;
    }

    public void submitFrame(byte[] rgbaPixels, int width, int height) {
        if (!initialized || gpuReconfigurePending || sourceTransitionPaused) return;
        if (rgbaPixels == null || rgbaPixels.length < width * height * 4) return;
        final int modelIdx = activeModelIndex;
        final GpuVariant gpuVariant = activeGpuVariant;
        if (gpuVariant != null) {
            // A failed delegate is sticky for this session. Keep the requested/
            // effective backend labeled GPU so the UI can report the actual
            // failed choice, but do not keep allocating frames and scheduling
            // a worker which ensureGpuVariantLoaded() has already declared
            // permanently unavailable.
            if (gpuVariant.permanentlyUnavailable) return;
            PendingFrame previous = latestGpuFrame.getAndSet(new PendingFrame(rgbaPixels, width, height, System.nanoTime()));
            if (previous != null) {
                droppedFrames.incrementAndGet();
            }
            scheduleGpuInference(gpuVariant);
            return;
        }
        // activeInterpreter is only the CPU model. Android's streamlined APK
        // deliberately bundles ZipDepth's GPU variant without any CPU models,
        // so requiring this field before checking activeGpuVariant discarded
        // every submitted frame and prevented the GPU model from lazy-loading.
        if (activeInterpreter == null) return;
        if (!isInferencing.compareAndSet(false, true)) {
            droppedFrames.incrementAndGet();
            return;
        }

        submittedFrames.incrementAndGet();
        final byte[] frameCopy = rgbaPixels;
        final long captureNs = System.nanoTime();
        executor.submit(() -> {
            long startTime = System.nanoTime();
            try {
                byte[] result = runCpuInference(modelIdx, frameCopy, width, height);
                if (result != null) {
                    latestDepthCaptureNs = captureNs;
                    latestDepthMap.set(result);
                }
            } catch (Exception e) {
                Log.e(TAG, "Async inference failed", e);
            } finally {
                isInferencing.set(false);
                long durationNs = System.nanoTime() - startTime;
                recordTelemetry(modelIdx, false, durationNs);
            }
        });
    }

    // Extracted (2026-08-24) so the GPU-failure fallback path in
    // runScheduledGpuInference() can dispatch to the right CPU model
    // generically instead of hardcoding tfliteMidas - MUST only be called
    // from the single-thread executor (same constraint as before extraction).
    private byte[] runCpuInference(int modelIdx, byte[] frameCopy, int width, int height) {
        if (modelIdx == 1) {
            return runInferenceDA(tfliteDA252, inputBufferDA252, outputBufferDA252, DA_252_INPUT_SIZE, frameCopy, width, height);
        } else if (modelIdx == 4) {
            return runInferenceYolo(tfliteYoloN384, inputBufferYoloN384, outputBufferYoloN384, YOLO_N_384_INPUT_SIZE, frameCopy, width, height);
        } else if (modelIdx == 5) {
            return runInferenceYolo(tfliteYoloS, inputBufferYoloS, outputBufferYoloS, YOLO_S_INPUT_SIZE, frameCopy, width, height);
        } else if (modelIdx == 7) {
            return runInferenceYolo(tfliteYoloN256, inputBufferYoloN256, outputBufferYoloN256, YOLO_N_256_INPUT_SIZE, frameCopy, width, height);
        } else if (modelIdx == 8) {
            return runInferenceYolo(tfliteYoloN320, inputBufferYoloN320, outputBufferYoloN320, YOLO_N_320_INPUT_SIZE, frameCopy, width, height);
        } else if (modelIdx == 10) {
            return runInferenceMidas(tfliteMidas192, inputBufferMidas192, outputBufferMidas192, MIDAS_192_INPUT_SIZE,
                    MIDAS_192_INPUT_SCALE, MIDAS_192_INPUT_ZERO_POINT, MIDAS_192_OUTPUT_SCALE, MIDAS_192_OUTPUT_ZERO_POINT,
                    frameCopy, width, height);
        } else if (modelIdx == 11) {
            return runInferenceDA(tfliteDA196, inputBufferDA196, outputBufferDA196, DA_196_INPUT_SIZE, frameCopy, width, height);
        } else if (modelIdx == 14 && tfliteZipDepth384 != null) {
            return runInferenceZipDepthCpu(tfliteZipDepth384, inputBufferZipDepth384, outputBufferZipDepth384,
                    ZIPDEPTH_384_GPU_INPUT_SIZE, frameCopy, width, height);
        } else if (modelIdx == 29 && tfliteZipDepth256 != null) {
            return runInferenceZipDepthCpu(tfliteZipDepth256, inputBufferZipDepth256, outputBufferZipDepth256,
                    ZIPDEPTH_256_GPU_INPUT_SIZE, frameCopy, width, height);
        } else {
            return runInferenceMidas(tfliteMidas, inputBufferMidas, outputBufferMidas, OUTPUT_SIZE,
                    MIDAS_INPUT_SCALE, MIDAS_INPUT_ZERO_POINT, MIDAS_OUTPUT_SCALE, MIDAS_OUTPUT_ZERO_POINT,
                    frameCopy, width, height);
        }
    }

    private byte[] runInferenceZipDepthCpu(Interpreter interp, ByteBuffer inputBuf, ByteBuffer outputBuf,
            int size, byte[] rgbaPixels, int width, int height) {
        inputBuf.rewind();
        outputBuf.rewind();

        int srcRowBytes = width * 4;
        float scaleX = (float) width / size;
        float scaleY = (float) height / size;
        for (int y = 0; y < size; y++) {
            int srcY = Math.min((int) (y * scaleY), height - 1);
            int srcRowOff = srcY * srcRowBytes;
            for (int x = 0; x < size; x++) {
                int srcX = Math.min((int) (x * scaleX), width - 1);
                int srcIdx = srcRowOff + srcX * 4;
                inputBuf.putFloat((rgbaPixels[srcIdx] & 0xFF) / 255.0f);
                inputBuf.putFloat((rgbaPixels[srcIdx + 1] & 0xFF) / 255.0f);
                inputBuf.putFloat((rgbaPixels[srcIdx + 2] & 0xFF) / 255.0f);
            }
        }
        inputBuf.rewind();

        interp.run(inputBuf, outputBuf);
        outputBuf.rewind();
        return postProcess(
                extractFloatOutput(outputBuf, size * size),
                size, size, false, DEFAULT_PERCENTILE_CLIP, 0.02f, 0.1f);
    }

    private void scheduleGpuInference(GpuVariant variant) {
        if (!initialized || variant.permanentlyUnavailable || activeGpuVariant != variant
                || !gpuWorkerScheduled.compareAndSet(false, true)) {
            return;
        }
        long delayNs = Math.max(0L, nextDispatchNs - System.nanoTime());
        executor.schedule(() -> runScheduledGpuInference(variant), delayNs, TimeUnit.NANOSECONDS);
    }

    private void runScheduledGpuInference(GpuVariant variant) {
        long startNs = System.nanoTime();
        // Publish the next deadline before clearing gpuWorkerScheduled. A
        // producer may submit while this inference is running; without this,
        // it can observe the previous (already-expired) deadline and enqueue
        // the next run immediately. Anchoring to this actual start keeps the
        // maximum rate at 20 Hz without accumulating missed deadlines.
        nextDispatchNs = startNs + GPU_INFERENCE_INTERVAL_NS;
        gpuWorkerScheduled.set(false);

        if (sourceTransitionPaused || !initialized || activeGpuVariant != variant) {
            latestGpuFrame.set(null);
            nextDispatchNs = 0;
            return;
        }

        PendingFrame frame = latestGpuFrame.getAndSet(null);
        if (frame == null) {
            return;
        }

        int fallbackModelIndex = activeModelIndex;
        isInferencing.set(true);
        submittedFrames.incrementAndGet();
        try {
            ensureGpuVariantLoaded(variant);
            if (variant.interp != null) {
                byte[] result = runInferenceGpu(variant, frame.pixels, frame.width, frame.height);
                if (result != null) {
                    latestDepthCaptureNs = frame.captureNs;
                    latestDepthMap.set(result);
                }
                // Only record telemetry for a real, successful invocation -
                // recording it on the failure branch below would report a
                // misleading ~0ms/~20Hz "it's running fine" readout (status
                // bar's AI3D:Xms/XHz) off stale lastGpu*Ns fields, exactly
                // the kind of invisible-failure this whole change is meant
                // to remove.
                recordTelemetry(fallbackModelIndex, true, System.nanoTime() - startNs);
            } else {
                // GPU delegate/model failed to load. No silent CPU
                // substitution (2026-08-30, explicit user request: "no
                // unnecessary fallbacks that aren't visible, especially on
                // Auto") - AI-3D depth simply stops producing new frames
                // instead of quietly switching backend out from under the
                // "GPU" the user (or Auto) actually selected. Sticky for the
                // rest of this session (permanentlyUnavailable, no per-frame
                // retry) - effectiveBackend/requestedBackend deliberately
                // left untouched so get_depth_backend_label() never has to
                // represent a third "GPU->CPU" hybrid state; the failure is
                // surfaced entirely through backendStatus (settings_controller.gd's
                // refresh_depth_backend_status() shows it persistently, not
                // just on the transition).
                markGpuVariantUnavailable(variant);
            }
        } catch (Exception | LinkageError e) {
            variant.failureReason = "GPU inference failed: " + e.getClass().getSimpleName();
            markGpuVariantUnavailable(variant);
            Log.e(TAG, "Async GPU inference failed", e);
        } finally {
            isInferencing.set(false);
        }

        // Don't keep rescheduling once permanently failed - variant.interp
        // will never become non-null again this session, so this would
        // otherwise busy-loop at the Hz cap rate doing nothing but logging.
        if (variant.interp != null && latestGpuFrame.get() != null && activeGpuVariant == variant) {
            scheduleGpuInference(variant);
        }
    }

    private void recordTelemetry(int modelIndex, boolean isGpu, long durationNs) {
        long nowNs = System.nanoTime();
        if (telemetryWindowStartNs == 0) {
            telemetryWindowStartNs = nowNs;
            telemetryTotalDurationNs = 0;
            telemetryTotalPrepareNs = 0;
            telemetryTotalInvokeNs = 0;
            telemetryTotalPostprocessNs = 0;
            telemetryCompletedFrames = 0;
        }
        telemetryTotalDurationNs += durationNs;
        if (isGpu) {
            telemetryTotalPrepareNs += lastGpuPrepareNs;
            telemetryTotalInvokeNs += lastGpuInvokeNs;
            telemetryTotalPostprocessNs += lastGpuPostprocessNs;
        } else {
            // CPU models do their preparation/invoke/postprocess inside one
            // method, so their comparable inference figure is the measured
            // worker duration. The old `|| !isGpu` reset above discarded the
            // window every frame and made the public CPU statistic stay 0.
            telemetryTotalInvokeNs += durationNs;
        }
        telemetryCompletedFrames++;
        long elapsedNs = nowNs - telemetryWindowStartNs;
        if (elapsedNs < 1_000_000_000L) return;

        float divisor = Math.max(telemetryCompletedFrames, 1);
        lastInferenceInvokeMs = telemetryTotalInvokeNs / divisor / 1_000_000.0f;
        lastInferenceHz = telemetryCompletedFrames * 1_000_000_000.0f / elapsedNs;
        long submitted = submittedFrames.getAndSet(0);
        long dropped = droppedFrames.getAndSet(0);
        lastDepthSkippedFrames = dropped;
        Log.i(TAG, String.format(java.util.Locale.US,
                "Perf: model=%s gpuApi=%s total=%.1fms prepare=%.1fms invoke=%.1fms post=%.1fms completed=%.1fHz submitted=%d dropped=%d",
                modelNameFor(modelIndex) + (isGpu ? "-GPU" : "-CPU"),
                isGpu ? (gpuApi == 0 ? "OpenCL" : "OpenGL") : "none",
                telemetryTotalDurationNs / divisor / 1_000_000.0f,
                telemetryTotalPrepareNs / divisor / 1_000_000.0f,
                lastInferenceInvokeMs,
                telemetryTotalPostprocessNs / divisor / 1_000_000.0f,
                lastInferenceHz, submitted, dropped));
        telemetryWindowStartNs = nowNs;
        telemetryTotalDurationNs = 0;
        telemetryTotalPrepareNs = 0;
        telemetryTotalInvokeNs = 0;
        telemetryTotalPostprocessNs = 0;
        telemetryCompletedFrames = 0;
    }

    public byte[] getLatestDepth() {
        return latestDepthMap.getAndSet(null);
    }

    public float getLastDepthAgeMs() {
        long captured = latestDepthCaptureNs;
        return captured == 0L ? 0f : (System.nanoTime() - captured) / 1_000_000.0f;
    }

    public int getLastDepthSkippedFrames() {
        return (int)Math.min(lastDepthSkippedFrames, Integer.MAX_VALUE);
    }

    // real (0..1 normalized pixel) -> quantized uint8, given a specific
    // model's own scale/zero_point - MiDaS-256 and MiDaS-192 are calibrated
    // independently and do NOT share these (confirmed via direct tensor
    // inspection: 192's input zero_point is 0, 256's is 24), so this can no
    // longer hardcode one model's constants.
    private static byte quantizeMidasInput(int rawPixelByte, float scale, int zeroPoint) {
        float real = (rawPixelByte & 0xFF) / 255.0f;
        int q = Math.round(real / scale) + zeroPoint;
        q = Math.max(0, Math.min(255, q));
        return (byte) q;
    }

    // size read as a param (not a shared constant) since DA-196 and DA-252
    // are genuinely different native resolutions (ViT patch-size-14
    // constraint - see MODEL_DA_196/252 comment). dilateAndBlur is FALSE for
    // both (2026-08-20, was TRUE/hardcoded) - see that comment for why.
    private byte[] runInferenceDA(Interpreter interp, ByteBuffer inputBuf, ByteBuffer outputBuf, int size, byte[] rgbaPixels, int width, int height) {
        inputBuf.rewind();
        outputBuf.rewind();

        int srcRowBytes = width * 4;
        float scaleX = (float) width / size;
        float scaleY = (float) height / size;

        for (int y = 0; y < size; y++) {
            int srcY = Math.min((int) (y * scaleY), height - 1);
            int srcRowOff = srcY * srcRowBytes;
            for (int x = 0; x < size; x++) {
                int srcX = Math.min((int) (x * scaleX), width - 1);
                int srcIdx = srcRowOff + srcX * 4;
                inputBuf.putFloat((rgbaPixels[srcIdx] & 0xFF) / 255.0f);
                inputBuf.putFloat((rgbaPixels[srcIdx + 1] & 0xFF) / 255.0f);
                inputBuf.putFloat((rgbaPixels[srcIdx + 2] & 0xFF) / 255.0f);
            }
        }
        inputBuf.rewind();

        interp.run(inputBuf, outputBuf);
        outputBuf.rewind();

        return postProcess(extractFloatOutput(outputBuf, size * size), size, false);
    }

    // YOLO26-depth's exported TFLite input tensor is NCHW (channel-planar:
    // every R value, then every G value, then every B value) rather than the
    // NHWC (per-pixel interleaved R,G,B) layout MiDaS/DA use - verified
    // directly against the exported model's input tensor shape, not assumed.
    // That means the usual sequential relative put()/putFloat() fill (which
    // writes one pixel's R,G,B consecutively) is wrong here: each channel
    // has to land in its own contiguous plane. Absolute-position putFloat(
    // index, value) writes let us fill all three planes in a single pass
    // over the source image instead of doing three separate passes.
    // Normalization is plain 0..1 (Ultralytics' standard convention), no
    // ImageNet mean/std - the model's own int8 quantization is internal to
    // the graph, invisible at this float32 I/O boundary.
    private byte[] runInferenceYolo(Interpreter interp, ByteBuffer inputBuf, ByteBuffer outputBuf, int size, byte[] rgbaPixels, int width, int height) {
        inputBuf.rewind();
        outputBuf.rewind();

        int srcRowBytes = width * 4;
        float scaleX = (float) width / size;
        float scaleY = (float) height / size;
        int planeElems = size * size;

        for (int y = 0; y < size; y++) {
            int srcY = Math.min((int) (y * scaleY), height - 1);
            int srcRowOff = srcY * srcRowBytes;
            int rowBase = y * size;
            for (int x = 0; x < size; x++) {
                int srcX = Math.min((int) (x * scaleX), width - 1);
                int srcIdx = srcRowOff + srcX * 4;
                int planeIdx = rowBase + x;
                inputBuf.putFloat(planeIdx * 4, (rgbaPixels[srcIdx] & 0xFF) / 255.0f);
                inputBuf.putFloat((planeElems + planeIdx) * 4, (rgbaPixels[srcIdx + 1] & 0xFF) / 255.0f);
                inputBuf.putFloat((planeElems * 2 + planeIdx) * 4, (rgbaPixels[srcIdx + 2] & 0xFF) / 255.0f);
            }
        }
        inputBuf.rewind();

        interp.run(inputBuf, outputBuf);
        outputBuf.rewind();

        // YOLO26-depth outputs regular/metric-style depth (larger value =
        // FARTHER) - the OPPOSITE convention from MiDaS/DA's inverse-depth
        // (larger value = NEARER). Confirmed via direct visual comparison
        // against MiDaS on real photos with clear foreground/background
        // structure (2026-08-19, both int8 and fp32 exports): YOLO's raw
        // output consistently had background surfaces reading as "near" and
        // foreground subjects reading as "far" - this, not model capacity,
        // is what was making the depth look "blended"/wrong on-device, since
        // postProcess()'s downstream pipeline (robustRange/normalize, the
        // heatmap's red=near/blue=far convention, and critically the warp
        // shader's parallax offset direction) all assume the MiDaS
        // convention throughout. Negating here - the one place that needs to
        // know about this per-model difference - keeps postProcess() itself
        // fully model-agnostic, matching every other model's call site.
        float[] raw = extractFloatOutput(outputBuf, planeElems);
        for (int i = 0; i < raw.length; i++) {
            raw[i] = -raw[i];
        }

        // No dilate/blur - same reasoning as MiDaS below (shader's joint-bilateral
        // upsample already handles edges better than a CPU blur would).
        return postProcess(raw, size, false, YOLO_PERCENTILE_CLIP);
    }

    // No dilate/blur here - the warp shader does its own edge-aware joint
    // bilateral upsample against the actual color frame
    // (depth_upsample.gdshader), which snaps depth to real edges instead of
    // averaging small objects (taskbar icons, widgets) away like a CPU blur
    // would. Takes its own scale/zero_point pair (2026-08-20) rather than
    // the module-level MIDAS_*_SCALE/ZERO_POINT constants directly - MiDaS-
    // 192 is independently calibrated from MiDaS-256 and would silently
    // produce garbage output if run through the other model's params (see
    // quantizeMidasInput()'s comment - this is the exact failure mode that
    // already burned this project once).
    private byte[] runInferenceMidas(Interpreter interp, ByteBuffer inputBuf, ByteBuffer outputBuf, int size,
                                       float inScale, int inZeroPoint, float outScale, int outZeroPoint,
                                       byte[] rgbaPixels, int width, int height) {
        inputBuf.rewind();
        outputBuf.rewind();

        int srcRowBytes = width * 4;
        float scaleX = (float) width / size;
        float scaleY = (float) height / size;

        for (int y = 0; y < size; y++) {
            int srcY = Math.min((int) (y * scaleY), height - 1);
            int srcRowOff = srcY * srcRowBytes;
            for (int x = 0; x < size; x++) {
                int srcX = Math.min((int) (x * scaleX), width - 1);
                int srcIdx = srcRowOff + srcX * 4;
                inputBuf.put(quantizeMidasInput(rgbaPixels[srcIdx], inScale, inZeroPoint));
                inputBuf.put(quantizeMidasInput(rgbaPixels[srcIdx + 1], inScale, inZeroPoint));
                inputBuf.put(quantizeMidasInput(rgbaPixels[srcIdx + 2], inScale, inZeroPoint));
            }
        }
        inputBuf.rewind();

        interp.run(inputBuf, outputBuf);
        outputBuf.rewind();

        return postProcess(dequantizeMidasOutput(outputBuf, size * size, outScale, outZeroPoint), size, false);
    }

    // Only ever called from the GPU inference worker (runScheduledGpuInference(),
    // itself only ever scheduled onto the single-thread executor) - MUST run
    // on that same thread, not eagerly in initialize() like every CPU model,
    // because the GPU delegate binds to whichever thread creates it and
    // every future interp.run() call has to happen on that same thread (see
    // MODEL_MIDAS_GPU's comment above). Loading it eagerly in initialize()
    // (which runs on the app's main/UI thread) would create the delegate on
    // the wrong thread entirely. Generalized (2026-08-24) from the original
    // MiDaS-256-GPU-only ensureMidasGpuLoaded() - each GpuVariant loads/fails
    // independently, so one model's GPU delegate failing doesn't affect
    // another's.
    private void ensureGpuVariantLoaded(GpuVariant v) {
        if (v.loadAttempted) return;
        v.loadAttempted = true;
        long loadStartNs = System.nanoTime();
        try {
            v.inputBuf = ByteBuffer.allocateDirect(v.inputWidth * v.inputHeight * 3 * 4)
                    .order(ByteOrder.nativeOrder());
            v.outputBuf = ByteBuffer.allocateDirect(v.outputWidth * v.outputHeight * 4)
                    .order(ByteOrder.nativeOrder());
            MappedByteBuffer buffer = loadModelFile(v.assetFile);
            long mappedNs = System.nanoTime();
            Log.i(TAG, String.format(java.util.Locale.US,
                    "%s asset mapped: %d bytes in %.1fms",
                    v.label, buffer.capacity(), (mappedNs - loadStartNs) / 1_000_000.0f));
            GpuDelegateFactory.Options gpuOptions = new GpuDelegateFactory.Options();
            // Matches Gilleece/moonlight-android-xr's own config - the model
            // is fp16, so allowing precision loss just means "run at the
            // model's own native precision" rather than upcasting to fp32.
            gpuOptions.setPrecisionLossAllowed(true);
            gpuOptions.setInferencePreference(GpuDelegateFactory.Options.INFERENCE_PREFERENCE_SUSTAINED_SPEED);
            // The bundled Nightfall LiteRT GPU JNI creates its Qualcomm OpenCL
            // context with CL_PRIORITY_HINT_LOW_QCOM. OpenCL is substantially
            // faster than LiteRT's OpenGL backend on Quest, while the context
            // priority keeps render work ahead of inference dispatches.
            gpuOptions.setForceBackend(gpuApi == 1
                    ? GpuDelegateFactory.Options.GpuBackend.OPENGL
                    : GpuDelegateFactory.Options.GpuBackend.OPENCL);
            Log.i(TAG, v.label + " GPU API: " + (gpuApi == 0 ? "OpenCL" : "OpenGL"));
            v.delegate = new GpuDelegate(gpuOptions);
            Interpreter.Options opts = new Interpreter.Options();
            opts.addDelegate(v.delegate);
            v.interp = new Interpreter(buffer, opts);
            int[] actualInputShape = v.interp.getInputTensor(0).shape();
            int[] actualOutputShape = v.interp.getOutputTensor(0).shape();
            int actualInputElements = 1;
            int actualOutputElements = 1;
            for (int dim : actualInputShape) actualInputElements *= dim;
            for (int dim : actualOutputShape) actualOutputElements *= dim;
            int expectedInputElements = v.inputWidth * v.inputHeight * 3;
            int expectedOutputElements = v.outputWidth * v.outputHeight;
            if (actualInputElements != expectedInputElements
                    || actualOutputElements != expectedOutputElements) {
                throw new IllegalStateException(String.format(java.util.Locale.US,
                        "%s tensor contract mismatch for %s: input=%s (%d, expected %d), output=%s (%d, expected %d)",
                        v.label, v.assetFile,
                        java.util.Arrays.toString(actualInputShape), actualInputElements, expectedInputElements,
                        java.util.Arrays.toString(actualOutputShape), actualOutputElements, expectedOutputElements));
            }
            validateGpuTensorShapes(v, actualInputShape, actualOutputShape);
            Log.i(TAG, String.format(java.util.Locale.US,
                    "%s model loaded from %s with GPU delegate in %.1fms; input=%s output=%s",
                    v.label, v.assetFile, (System.nanoTime() - mappedNs) / 1_000_000.0f,
                    java.util.Arrays.toString(actualInputShape),
                    java.util.Arrays.toString(actualOutputShape)));
        } catch (Exception | LinkageError e) {
            Log.w(TAG, v.label + " model/GPU delegate not available", e);
            v.failureReason = "GPU delegate initialization failed: " + e.getClass().getSimpleName();
            v.interp = null;
            if (v.delegate != null) {
                v.delegate.close();
                v.delegate = null;
            }
        }
    }

    // NHWC (per-pixel interleaved, same fill order as runInferenceDA/Midas -
    // NOT the NCHW channel-planar fill the CPU YOLO26 models need) and plain
    // float32 I/O, verified directly against each exported model (see
    // MODEL_MIDAS_GPU's comment for why this is float32, not fp16, despite
    // running through the GPU delegate). MiDaS's GPU exports bake ImageNet
    // normalization into the graph itself; YOLO26-N-384-GPU's export needs
    // no normalization at all (Ultralytics' plain 0..1 convention) - either
    // way this sends the exact same plain 0..1 pixel/255.0f every model here
    // uses, any graph-internal preprocessing is invisible at this boundary.
    // Only valid for a NHWC-layout GPU export (see GpuVariant's own comment
    // above) - a future GPU variant exported with a different layout (e.g.
    // NCHW) would need its own fill function rather than
    // reusing this one.
    private byte[] runInferenceGpu(GpuVariant v, byte[] rgbaPixels, int width, int height) {
        lastGpuPrepareNs = 0;
        lastGpuInvokeNs = 0;
        lastGpuPostprocessNs = 0;
        if (v.interp == null) return null;
        long prepareStartNs = System.nanoTime();
        v.inputBuf.rewind();
        v.outputBuf.rewind();

        int srcRowBytes = width * 4;
        int imageHeight = v.imageHeight();
        float scaleX = (float) width / v.inputWidth;
        float scaleY = (float) height / imageHeight;

        for (int y = 0; y < v.inputHeight; y++) {
            // Padding rows repeat the image's first and last rows.
            int imageY = Math.min(Math.max(y - v.padRows, 0), imageHeight - 1);
            int srcY = Math.min((int) (imageY * scaleY), height - 1);
            int srcRowOff = srcY * srcRowBytes;
            for (int x = 0; x < v.inputWidth; x++) {
                int srcX = Math.min((int) (x * scaleX), width - 1);
                int srcIdx = srcRowOff + srcX * 4;
                v.inputBuf.putFloat((rgbaPixels[srcIdx] & 0xFF) / 255.0f);
                v.inputBuf.putFloat((rgbaPixels[srcIdx + 1] & 0xFF) / 255.0f);
                v.inputBuf.putFloat((rgbaPixels[srcIdx + 2] & 0xFF) / 255.0f);
            }
        }
        v.inputBuf.rewind();
        lastGpuPrepareNs = System.nanoTime() - prepareStartNs;

        long invokeStartNs = System.nanoTime();
        v.interp.run(v.inputBuf, v.outputBuf);
        lastGpuInvokeNs = System.nanoTime() - invokeStartNs;
        v.outputBuf.rewind();

        long postprocessStartNs = System.nanoTime();
        int outputCount = v.outputWidth * v.outputHeight;
        float[] raw = extractFloatOutput(v.outputBuf, outputCount);
        if (v.packed2x2Output) {
            raw = unpack2x2Depth(raw, v.outputWidth, v.outputHeight);
        }
        // Unpack first, then crop: an odd pad (13 rows) would split the
        // packed 2x2 blocks.
        if (v.padRows > 0) {
            raw = Arrays.copyOfRange(raw, v.padRows * v.outputWidth,
                    (v.padRows + v.mapHeight()) * v.outputWidth);
        }
        byte[] result = postProcess(raw,
                v.outputWidth, v.mapHeight(), false, DEFAULT_PERCENTILE_CLIP,
                v.depthTauSeconds, v.rangeTauSeconds);
        if (parityCaptureEnabled && !parityCapturedAssets.contains(v.assetFile)) {
            parityCapturedAssets.add(v.assetFile);
            saveParityCapture(v, rgbaPixels, width, height, raw, result);
        }
        lastGpuPostprocessNs = System.nanoTime() - postprocessStartNs;
        return result;
    }

    // Explicitly opt-in, local-only diagnostic. No frame copies or filesystem
    // checks during normal inference. Captures may contain desktop content.
    private void saveParityCapture(GpuVariant v, byte[] rgba, int width, int height,
            float[] raw, byte[] processed) {
        try {
            java.io.File external = appContext.getExternalFilesDir(null);
            if (external == null) throw new IOException("External app storage unavailable");
            java.io.File directory = new java.io.File(external, "depth-parity");
            if (!directory.isDirectory() && !directory.mkdirs()) throw new IOException("Cannot create capture directory");
            String stem = v.assetFile.replace(".tflite", "");
            int[] colors = new int[width * height];
            for (int i = 0; i < colors.length; i++) {
                int p = i * 4;
                colors[i] = android.graphics.Color.rgb(rgba[p] & 255, rgba[p + 1] & 255, rgba[p + 2] & 255);
            }
            android.graphics.Bitmap bitmap = android.graphics.Bitmap.createBitmap(colors, width, height,
                    android.graphics.Bitmap.Config.ARGB_8888);
            try (java.io.FileOutputStream stream = new java.io.FileOutputStream(new java.io.File(directory, stem + "-input.png"))) {
                if (!bitmap.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, stream)) throw new IOException("PNG compression failed");
            } finally {
                bitmap.recycle();
            }
            ByteBuffer floats = ByteBuffer.allocate(raw.length * 4).order(ByteOrder.LITTLE_ENDIAN);
            for (float value : raw) floats.putFloat(value);
            try (java.io.FileOutputStream stream = new java.io.FileOutputStream(new java.io.File(directory, stem + "-raw.f32"))) {
                stream.write(floats.array());
            }
            try (java.io.FileOutputStream stream = new java.io.FileOutputStream(new java.io.File(directory, stem + "-processed.u8"))) {
                stream.write(processed);
            }
            org.json.JSONObject metadata = new org.json.JSONObject();
            metadata.put("asset", v.assetFile);
            metadata.put("capture_width", width);
            metadata.put("capture_height", height);
            metadata.put("input_width", v.inputWidth);
            metadata.put("input_height", v.inputHeight);
            metadata.put("map_width", v.outputWidth);
            metadata.put("map_height", v.mapHeight());
            metadata.put("pad_rows", v.padRows);
            metadata.put("smooth_lo", smoothLo);
            metadata.put("smooth_hi", smoothHi);
            try (java.io.FileOutputStream stream = new java.io.FileOutputStream(new java.io.File(directory, stem + ".json"))) {
                stream.write(metadata.toString(2).getBytes(java.nio.charset.StandardCharsets.UTF_8));
            }
            Log.i(TAG, "Depth parity capture saved: " + stem);
        } catch (Exception error) {
            Log.w(TAG, "Depth parity capture failed", error);
        }
    }

    /** Reproduce pixel_shuffle(scale=2) for a NHWC [H/2,W/2,4] tensor. */
    private static float[] unpack2x2Depth(float[] packed, int outputWidth, int outputHeight) {
        int packedWidth = outputWidth / 2;
        int packedHeight = outputHeight / 2;
        float[] unpacked = new float[outputWidth * outputHeight];
        for (int y = 0; y < packedHeight; y++) {
            int topRow = (y * 2) * outputWidth;
            int bottomRow = topRow + outputWidth;
            int packedRow = y * packedWidth * 4;
            for (int x = 0; x < packedWidth; x++) {
                int source = packedRow + x * 4;
                int targetX = x * 2;
                unpacked[topRow + targetX] = Math.max(0.0f, packed[source]);
                unpacked[topRow + targetX + 1] = Math.max(0.0f, packed[source + 1]);
                unpacked[bottomRow + targetX] = Math.max(0.0f, packed[source + 2]);
                unpacked[bottomRow + targetX + 1] = Math.max(0.0f, packed[source + 3]);
            }
        }
        return unpacked;
    }

    private static void validateGpuTensorShapes(GpuVariant v, int[] inputShape, int[] outputShape) {
        if (!v.packed2x2Output) return;
        int[] expectedInput = {1, v.inputHeight, v.inputWidth, 3};
        int[] expectedOutput = {1, v.outputHeight / 2, v.outputWidth / 2, 4};
        if (!Arrays.equals(inputShape, expectedInput)) {
            throw new IllegalStateException(v.label + " unexpected input shape "
                    + Arrays.toString(inputShape) + ", expected " + Arrays.toString(expectedInput));
        }
        if (!Arrays.equals(outputShape, expectedOutput)) {
            throw new IllegalStateException(v.label + " unexpected output shape "
                    + Arrays.toString(outputShape) + ", expected " + Arrays.toString(expectedOutput));
        }
    }

    // dequantize (quantized - zero_point) * scale, given a specific model's
    // own scale/zero_point (see runInferenceMidas()'s comment for why this
    // can't be a shared constant anymore).
    private static float[] dequantizeMidasOutput(ByteBuffer output, int count, float scale, int zeroPoint) {
        output.rewind();
        float[] raw = new float[count];
        for (int i = 0; i < count; i++) {
            int q = output.get(i) & 0xFF;
            raw[i] = (q - zeroPoint) * scale;
        }
        return raw;
    }

    // Plain float32 output tensor extraction, for models that genuinely are
    // float32 (runInferenceDA) - not quantized like the w8a8 MiDaS model.
    private static float[] extractFloatOutput(ByteBuffer output, int count) {
        output.rewind();
        FloatBuffer floatOut = output.asFloatBuffer();
        float[] raw = new float[count];
        for (int i = 0; i < count; i++) {
            raw[i] = floatOut.get(i);
        }
        return raw;
    }

    // Ported from Gilleece/moonlight-android-xr's xr_renderer.c
    // nativeUploadDepth()/robustRange(): literal per-frame min/max lets a
    // single stray pixel own the whole mapping - on one of their measured
    // frames the 2nd..98th percentile span was only 638 of an 805-wide
    // min/max range, meaning a fifth of the usable 0..1 depth range was
    // being spent on a handful of outlier pixels instead of the actual
    // scene. Our old code did exactly that (literal min/max), and did it
    // TWICE (once on the raw model output, again on the already-smoothed
    // result), compounding the loss - this was very likely the dominant
    // cause of the depth effect measuring "shallow" even after the warp
    // itself got fixed, more so than the parallax constant.
    private static final int HIST_BINS = 512;
    private static final float DEFAULT_PERCENTILE_CLIP = 0.02f;
    // YOLO26-N only (2026-08-19) - see postProcess()'s percentileClip param
    // comment. Starting point for the "tighter clip -> more contrast"
    // experiment; tune further based on how it looks on-device.
    private static final float YOLO_PERCENTILE_CLIP = 0.10f;
    // How fast the normalization RANGE itself (smoothLo/smoothHi) and the
    // final per-texel depth values (in temporalSmooth) track new inferences -
    // expressed as TIME CONSTANTS (seconds), not fixed per-call blend
    // factors like the old RANGE_ALPHA/DEPTH_ALPHA this replaces (2026-08-19).
    // A fixed per-call alpha means the REAL-TIME smoothing strength scales
    // with how often postProcess() actually gets called - and that call
    // rate now genuinely differs per model (confirmed on-device: MiDaS
    // ~6.9Hz achieved vs YOLO26-N ~10Hz, both gated by their own inference
    // time via submitFrame()'s isInferencing lock, regardless of the shared
    // 20Hz submit_interval target). At the SAME fixed alpha, YOLO26-N's
    // faster real cadence made it re-converge toward each new (noisy)
    // estimate faster in wall-clock terms than MiDaS - visibly grainier/
    // less smooth despite using identical constants, not because the model
    // itself is noisier. Converting to alpha_eff = 1 - exp(-dt/tau) (dt =
    // actual elapsed time since the last call, not the nominal interval)
    // makes the REAL-TIME convergence rate the same regardless of call
    // frequency: a model calling more often blends by a smaller amount
    // more often, netting out to the same overall smoothing per second as
    // a model calling less often with a larger per-call blend - instead of
    // just applying a stronger blend more often.
    // Tau values are derived from the OLD alpha constants evaluated at
    // MiDaS's own typical achieved interval (~145ms, ~6.9Hz) specifically so
    // MiDaS's current, confirmed-good "nicely defined and smooth" feel is
    // preserved almost exactly at its own cadence (alpha_eff varies slightly
    // with MiDaS's natural per-frame timing jitter now instead of being
    // pinned at a single value, which is more correct, not a regression):
    // tau = dt_ref / -ln(1 - alpha) -> RANGE: 0.145 / -ln(0.85) ~= 0.89,
    // DEPTH: 0.145 / -ln(0.40) ~= 0.158.
    private static final float RANGE_TAU_SECONDS = 0.89f;
    private static final float DEPTH_TAU_SECONDS = 0.158f;
    // Moonlight Android XR's depthAlpha=0.60/rangeAlpha=0.15 defaults,
    // converted from fixed-per-update factors to cadence-independent time
    // constants at their intended 20 Hz update rate:
    // tau = 0.05 / -ln(1 - alpha).
    private static final float ZIPDEPTH_DEPTH_TAU_SECONDS = 0.055f;
    private static final float ZIPDEPTH_RANGE_TAU_SECONDS = 0.308f;
    private float smoothLo = 0.0f;
    private float smoothHi = 1.0f;
    private boolean rangeValid = false;
    // 0 (not System.nanoTime(), which can legitimately be 0 or negative on
    // some clocks) means "no previous call yet" - reset alongside
    // smoothedDepthFloat/rangeValid in setActiveModel() on a model switch so
    // the dt clock doesn't measure time since a DIFFERENT model's last call.
    private long lastPostProcessTimeNs = 0;

    // Takes the already-decoded real-valued depth array, not a raw
    // ByteBuffer - the float32 output tensor (runInferenceDA) and the
    // quantized UINT8 one (runInferenceMidas) decode completely differently
    // at the source (see each call site), and this logic downstream is
    // identical either way once it's a plain float[].
    private byte[] postProcess(float[] raw, int size, boolean dilateAndBlur) {
        return postProcess(raw, size, dilateAndBlur, DEFAULT_PERCENTILE_CLIP, DEPTH_TAU_SECONDS, RANGE_TAU_SECONDS);
    }

    // percentileClip: how much of the raw output's histogram tails to trim
    // before stretching the rest to fill 0..1 - see robustRange(). Exposed
    // per-call (2026-08-19) for YOLO26-N specifically: its raw foreground/
    // background separation looked visibly "blended" next to MiDaS's at the
    // same 2%/98% default, plausibly because a smaller network + int8
    // quantization leaves less real dynamic range to work with, so the
    // default trim doesn't concentrate the stretch onto the scene's actual
    // structure as effectively. A tighter clip forces more of the 0..1 range
    // onto whatever real separation the model DOES have, at the cost of
    // clipping more of the tails (already-somewhat-arbitrary content anyway,
    // per robustRange()'s own reasoning below). Cheap - just changes two
    // threshold constants passed into an existing histogram scan, no
    // measurable added compute, and doesn't touch MiDaS/DA's own call sites.
    private byte[] postProcess(float[] raw, int size, boolean dilateAndBlur, float percentileClip) {
        return postProcess(raw, size, dilateAndBlur, percentileClip, DEPTH_TAU_SECONDS, RANGE_TAU_SECONDS);
    }

    // depthTauSeconds/rangeTauSeconds: exposed per-call (2026-09-04) for
    // ZipDepth-GPU specifically - both were tuned solely for MiDaS's own
    // noise/cadence (see the tau-derivation comment above DEPTH_TAU_SECONDS)
    // and applied globally regardless of which model actually produced the
    // frame. A clean, fast, deterministic model like ZipDepth doesn't have
    // MiDaS's frame-to-frame jitter to hide, so the same ~0.16s depth tau
    // just reads as unwanted motion blur/lag (reported 2026-09-04: "the
    // depthmap seems to blur into each other every frame"). GpuVariant now
    // carries its own tau pair; every other call site keeps passing the
    // global constants via the overloads above, unchanged.
    private byte[] postProcess(float[] raw, int size, boolean dilateAndBlur, float percentileClip,
            float depthTauSeconds, float rangeTauSeconds) {
        return postProcess(raw, size, size, dilateAndBlur, percentileClip,
                depthTauSeconds, rangeTauSeconds);
    }

    private byte[] postProcess(float[] raw, int width, int height, boolean dilateAndBlur,
            float percentileClip, float depthTauSeconds, float rangeTauSeconds) {
        int count = width * height;

        long now = System.nanoTime();
        // Clamped to [1/60, 1.0]s - the lower bound guards against a
        // near-zero/degenerate dt inflating alpha_eff toward 1 (an
        // effectively unsmoothed passthrough) if postProcess() were ever
        // somehow called twice in the same instant; the upper bound caps
        // the opposite case (a long stall making the very next update jump
        // by an enormous, saturated alpha instead of just converging fully,
        // which happens anyway once dt exceeds a few tau's worth of time).
        float dt = lastPostProcessTimeNs == 0 ? depthTauSeconds
                : Math.max(1f / 60f, Math.min((now - lastPostProcessTimeNs) / 1_000_000_000f, 1.0f));
        lastPostProcessTimeNs = now;

        float[] loHi = robustRange(raw, count, percentileClip);
        if (!rangeValid) {
            smoothLo = loHi[0];
            smoothHi = loHi[1];
            rangeValid = true;
        } else {
            float rangeAlpha = 1f - (float) Math.exp(-dt / rangeTauSeconds);
            smoothLo += rangeAlpha * (loHi[0] - smoothLo);
            smoothHi += rangeAlpha * (loHi[1] - smoothHi);
        }
        float scale = 1.0f / Math.max(smoothHi - smoothLo, 1e-6f);

        float[] normalized = new float[count];
        for (int i = 0; i < count; i++) {
            float v = (raw[i] - smoothLo) * scale;
            normalized[i] = Math.max(0.0f, Math.min(1.0f, v));
        }

        float[] preSmooth = normalized;
        if (dilateAndBlur) {
            float[] dilated = dilate(normalized, width, height, 6);
            preSmooth = separableBoxBlur(dilated, width, height, 14);
        }
        float[] smoothed = temporalSmooth(preSmooth, count, dt, depthTauSeconds);

        byte[] depthBytes = new byte[count];
        for (int i = 0; i < count; i++) {
            float v = Math.max(0.0f, Math.min(1.0f, smoothed[i]));
            depthBytes[i] = (byte) (v * 255.0f);
        }
        return depthBytes;
    }

    // percentileClip/(1-percentileClip) percentile of the model output (e.g.
    // 0.02 -> 2nd/98th), via a histogram - see the postProcess() comment
    // above for why this replaces literal min/max, and postProcess()'s
    // percentileClip param comment for why this is tunable per call now.
    private float[] robustRange(float[] v, int count, float percentileClip) {
        float lo = v[0], hi = v[0];
        for (int i = 1; i < count; i++) {
            if (v[i] < lo) lo = v[i];
            if (v[i] > hi) hi = v[i];
        }
        if (hi <= lo) {
            return new float[]{lo, lo + 1.0f};
        }

        int[] hist = new int[HIST_BINS];
        float binScale = HIST_BINS / (hi - lo);
        for (int i = 0; i < count; i++) {
            int b = (int) ((v[i] - lo) * binScale);
            if (b < 0) b = 0;
            if (b >= HIST_BINS) b = HIST_BINS - 1;
            hist[b]++;
        }

        int loTarget = (int) (count * percentileClip);
        int hiTarget = (int) (count * (1.0f - percentileClip));
        int acc = 0;
        int loBin = 0, hiBin = HIST_BINS - 1;
        for (int b = 0; b < HIST_BINS; b++) {
            acc += hist[b];
            if (acc >= loTarget) {
                loBin = b;
                break;
            }
        }
        acc = 0;
        for (int b = 0; b < HIST_BINS; b++) {
            acc += hist[b];
            if (acc >= hiTarget) {
                hiBin = b;
                break;
            }
        }

        float binWidth = (hi - lo) / HIST_BINS;
        float robustLo = lo + loBin * binWidth;
        float robustHi = lo + (hiBin + 1) * binWidth;
        if (robustHi <= robustLo) {
            robustHi = robustLo + 1e-3f;
        }
        return new float[]{robustLo, robustHi};
    }

    private float[] dilate(float[] depth, int width, int height, int radius) {
        float[] horizontal = new float[depth.length];
        for (int y = 0; y < height; y++) {
            for (int x = 0; x < width; x++) {
                float maxVal = 0.0f;
                for (int dx = -radius; dx <= radius; dx++) {
                    int nx = Math.min(Math.max(x + dx, 0), width - 1);
                    float v = depth[y * width + nx];
                    if (v > maxVal) maxVal = v;
                }
                horizontal[y * width + x] = maxVal;
            }
        }
        float[] result = new float[depth.length];
        for (int y = 0; y < height; y++) {
            for (int x = 0; x < width; x++) {
                float maxVal = 0.0f;
                for (int dy = -radius; dy <= radius; dy++) {
                    int ny = Math.min(Math.max(y + dy, 0), height - 1);
                    float v = horizontal[ny * width + x];
                    if (v > maxVal) maxVal = v;
                }
                result[y * width + x] = maxVal;
            }
        }
        return result;
    }

    private float[] separableBoxBlur(float[] depth, int width, int height, int radius) {
        float[] horizontal = new float[depth.length];
        int diam = radius * 2 + 1;
        for (int y = 0; y < height; y++) {
            float sum = 0.0f;
            for (int x = -radius; x <= radius; x++) {
                int nx = Math.min(Math.max(x, 0), width - 1);
                sum += depth[y * width + nx];
            }
            horizontal[y * width] = sum / diam;
            for (int x = 1; x < width; x++) {
                int addX = Math.min(x + radius, width - 1);
                int remX = Math.max(x - radius - 1, 0);
                sum += depth[y * width + addX] - depth[y * width + remX];
                horizontal[y * width + x] = sum / diam;
            }
        }
        float[] result = new float[depth.length];
        for (int x = 0; x < width; x++) {
            float sum = 0.0f;
            for (int y = -radius; y <= radius; y++) {
                int ny = Math.min(Math.max(y, 0), height - 1);
                sum += horizontal[ny * width + x];
            }
            result[x] = sum / diam;
            for (int y = 1; y < height; y++) {
                int addY = Math.min(y + radius, height - 1);
                int remY = Math.max(y - radius - 1, 0);
                sum += horizontal[addY * width + x] - horizontal[remY * width + x];
                result[y * width + x] = sum / diam;
            }
        }
        return result;
    }

    // Per-texel EMA, real-time-rate (not fixed-per-call) via DEPTH_TAU_SECONDS
    // - see its comment above for why. Values entering here are already
    // normalized into a stable [0,1] band by postProcess()'s robust+smoothed
    // range, so a simple time-scaled blend is enough. The previous version
    // (before even the fixed-alpha one) instead measured how much the WHOLE
    // frame changed and picked a smoothing amount from that, which could hit
    // exactly zero on a fully static desktop (the common case) and
    // permanently freeze the entire depth map at whatever one inference
    // produced - small/ambiguous static elements (a clock widget, a subtly-3D
    // background) that happened to get a weak first estimate stayed weak
    // forever. A rate that never truly reaches zero (dt-scaled or not) keeps
    // denoising even when nothing on screen is moving.
    private float[] temporalSmooth(float[] newDepth, int len, float dt, float depthTauSeconds) {
        if (smoothedDepthFloat == null || smoothedDepthFloat.length != len) {
            smoothedDepthFloat = newDepth.clone();
            return newDepth;
        }

        float depthAlpha = 1f - (float) Math.exp(-dt / depthTauSeconds);
        float[] result = new float[len];
        for (int i = 0; i < len; i++) {
            float prev = smoothedDepthFloat[i];
            float curr = newDepth[i];
            result[i] = prev + depthAlpha * (curr - prev);
        }
        smoothedDepthFloat = result;

        return result;
    }

    public synchronized void close() {
        if (tfliteMidas != null) {
            tfliteMidas.close();
            tfliteMidas = null;
        }
        if (tfliteMidas192 != null) {
            tfliteMidas192.close();
            tfliteMidas192 = null;
        }
        if (tfliteDA196 != null) {
            tfliteDA196.close();
            tfliteDA196 = null;
        }
        if (tfliteDA252 != null) {
            tfliteDA252.close();
            tfliteDA252 = null;
        }
        if (tfliteYoloN256 != null) {
            tfliteYoloN256.close();
            tfliteYoloN256 = null;
        }
        if (tfliteYoloN320 != null) {
            tfliteYoloN320.close();
            tfliteYoloN320 = null;
        }
        if (tfliteYoloN384 != null) {
            tfliteYoloN384.close();
            tfliteYoloN384 = null;
        }
        if (tfliteYoloS != null) {
            tfliteYoloS.close();
            tfliteYoloS = null;
        }
        if (tfliteZipDepth384 != null) {
            tfliteZipDepth384.close();
            tfliteZipDepth384 = null;
        }
        if (tfliteZipDepth256 != null) {
            tfliteZipDepth256.close();
            tfliteZipDepth256 = null;
        }
        for (GpuVariant v : gpuVariants.values()) {
            releaseGpuVariant(v);
        }
        gpuVariants.clear();
        activeGpuVariant = null;
        activeInterpreter = null;
        initialized = false;
        executor.shutdownNow();
    }

    // Native output resolution of whichever model is currently active - the
    // caller (depth_estimator.gd) sizes its viewport/texture off this, so it
    // has to reflect activeModelIndex rather than a single fixed constant.
    // Every YOLO26-N variant and -S run at different resolutions from each
    // other, not just from MiDaS/DA.
    private int getCpuModelSize() {
        if (activeModelIndex == 1) {
            return DA_252_INPUT_SIZE;
        }
        if (activeModelIndex == 4) {
            return YOLO_N_384_INPUT_SIZE;
        }
        if (activeModelIndex == 5) {
            return YOLO_S_INPUT_SIZE;
        }
        if (activeModelIndex == 7) {
            return YOLO_N_256_INPUT_SIZE;
        }
        if (activeModelIndex == 8) {
            return YOLO_N_320_INPUT_SIZE;
        }
        if (activeModelIndex == 10) {
            return MIDAS_192_INPUT_SIZE;
        }
        if (activeModelIndex == 11) {
            return DA_196_INPUT_SIZE;
        }
        if (activeModelIndex == 14 && tfliteZipDepth384 != null) {
            return ZIPDEPTH_384_GPU_INPUT_SIZE;
        }
        if (activeModelIndex == 29 && tfliteZipDepth256 != null) {
            return ZIPDEPTH_256_GPU_INPUT_SIZE;
        }
        return OUTPUT_SIZE;
    }

    public int getModelWidth() {
        GpuVariant variant = activeGpuVariant;
        return variant != null ? variant.outputWidth : getCpuModelSize();
    }

    public int getModelHeight() {
        GpuVariant variant = activeGpuVariant;
        return variant != null ? variant.mapHeight() : getCpuModelSize();
    }

    public int getModelInputWidth() {
        GpuVariant variant = activeGpuVariant;
        return variant != null ? variant.inputWidth : getCpuModelSize();
    }

    public int getModelInputHeight() {
        GpuVariant variant = activeGpuVariant;
        return variant != null ? variant.imageHeight() : getCpuModelSize();
    }

    // Kept for older native callers; square models return their normal size,
    // while rectangular models return the width. New code must use both
    // getModelWidth() and getModelHeight().
    public int getModelSize() {
        return getModelWidth();
    }

    public boolean isInitialized() {
        return initialized;
    }

    private MappedByteBuffer loadModelFile(String filename) throws IOException {
        try (AssetFileDescriptor fd = appContext.getAssets().openFd(filename);
             FileInputStream is = new FileInputStream(fd.getFileDescriptor())) {
            FileChannel ch = is.getChannel();
            long offset = fd.getStartOffset();
            long length = fd.getDeclaredLength();
            return ch.map(FileChannel.MapMode.READ_ONLY, offset, length);
        }
    }
}
