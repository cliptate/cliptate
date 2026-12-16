// Adapted from Neywa-Labs/mlx-audio-swift v0.2.2 (MIT, © 2025 Prince Canuma).
import MLX
import MLXRandom

/// Python MLX precompiles these operations with precise math. MLX Swift's JIT
/// defaults to fast FP32 functions even when the Xcode build uses safe math.
/// Keep the frontend in float32 and select precise functions explicitly so BF16
/// rounding does not amplify a one-ULP difference into different encoder states.
enum CohereTranscribe2AudioMath {
    private static let kernel = MLXFast.metalKernel(
        name: "cohere_transcribe2_precise_audio", inputNames: ["input", "exponent"],
        outputNames: ["output"],
        source: """
            uint i = thread_position_in_grid.x;
            if constexpr (operation == 0) output[i] = metal::precise::log(input[i]);
            if constexpr (operation == 1) output[i] = metal::precise::sqrt(input[i]);
            if constexpr (operation == 2) output[i] = metal::precise::pow(input[i], exponent);
            if constexpr (operation == 3) output[i] = cohere_erfinv(input[i]);
            """,
        // Inverse-erf approximation from MLX's backend/metal/kernels/erf.h.
        // Copyright © 2023 Apple Inc. (MIT license).
        header: """
            float cohere_erfinv(float a) {
              auto t = metal::fma(a, 0.0f - a, 1.0f);
              t = metal::precise::log(t);
              float p;
              if (metal::abs(t) > 6.125f) { // maximum ulp error = 2.35793
                p = 3.03697567e-10f; //  0x1.4deb44p-32
                p = metal::fma(p, t, 2.93243101e-8f); //  0x1.f7c9aep-26
                p = metal::fma(p, t, 1.22150334e-6f); //  0x1.47e512p-20
                p = metal::fma(p, t, 2.84108955e-5f); //  0x1.dca7dep-16
                p = metal::fma(p, t, 3.93552968e-4f); //  0x1.9cab92p-12
                p = metal::fma(p, t, 3.02698812e-3f); //  0x1.8cc0dep-9
                p = metal::fma(p, t, 4.83185798e-3f); //  0x1.3ca920p-8
                p = metal::fma(p, t, -2.64646143e-1f); // -0x1.0eff66p-2
                p = metal::fma(p, t, 8.40016484e-1f); //  0x1.ae16a4p-1
              } else { // maximum ulp error = 2.35002
                p = 5.43877832e-9f; //  0x1.75c000p-28
                p = metal::fma(p, t, 1.43285448e-7f); //  0x1.33b402p-23
                p = metal::fma(p, t, 1.22774793e-6f); //  0x1.499232p-20
                p = metal::fma(p, t, 1.12963626e-7f); //  0x1.e52cd2p-24
                p = metal::fma(p, t, -5.61530760e-5f); // -0x1.d70bd0p-15
                p = metal::fma(p, t, -1.47697632e-4f); // -0x1.35be90p-13
                p = metal::fma(p, t, 2.31468678e-3f); //  0x1.2f6400p-9
                p = metal::fma(p, t, 1.15392581e-2f); //  0x1.7a1e50p-7
                p = metal::fma(p, t, -2.32015476e-1f); // -0x1.db2aeep-3
                p = metal::fma(p, t, 8.86226892e-1f); //  0x1.c5bf88p-1
              }
              return a * p;
            }
            """)

    private static func apply(_ input: MLXArray, operation: Int) -> MLXArray {
        guard input.size > 0 else { return input.asType(.float32) }
        return kernel(
            [input.asType(.float32), MLXArray(Float(2))], template: [("operation", operation)],
            grid: (input.size, 1, 1), threadGroup: (min(input.size, 256), 1, 1),
            outputShapes: [input.shape], outputDTypes: [.float32])[0]
    }

    static func log(_ input: MLXArray) -> MLXArray {
        Device.defaultDevice() == .gpu ? apply(input, operation: 0) : MLX.log(input)
    }

    static func sqrt(_ input: MLXArray) -> MLXArray {
        Device.defaultDevice() == .gpu ? apply(input, operation: 1) : MLX.sqrt(input)
    }

    static func powerOfTwo(_ input: MLXArray) -> MLXArray {
        Device.defaultDevice() == .gpu ? apply(input, operation: 2) : MLX.pow(input, Float(2))
    }

    static func normal(count: Int) -> MLXArray {
        let key = MLXRandom.key(UInt64(count))
        guard Device.defaultDevice() == .gpu else { return MLXRandom.normal([count], key: key) }
        // The same Threefry uniform samples and inverse-erf transform as MLXRandom.normal.
        let uniform = MLXRandom.uniform(Float(-1).nextUp ..< Float(1), [count], key: key)
        return Float(Double(2).squareRoot()) * apply(uniform, operation: 3)
    }
}
