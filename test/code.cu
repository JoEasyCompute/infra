#include <cerrno>
#include <chrono>
#include <climits>
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <cstring>
#include <cuda_runtime.h>

#define CUDA_CHECK(call)                                                       \
    do {                                                                       \
        cudaError_t _e = (call);                                               \
        if (_e != cudaSuccess) {                                               \
            fprintf(stderr, "CUDA error %s:%d: %s\n", __FILE__, __LINE__,      \
                    cudaGetErrorString(_e));                                   \
            exit(EXIT_FAILURE);                                                \
        }                                                                      \
    } while (0)

#define ITERS 100000u

__global__ void stress_kernel(uint32_t *sink, uint32_t seed) {
    uint32_t idx = blockIdx.x * blockDim.x + threadIdx.x;

    uint32_t a = seed ^ (idx * 2654435761u);
    uint32_t b = idx + 0x9E3779B9u;
    uint32_t c = ~idx;

    #pragma unroll 8
    for (uint32_t i = 0; i < ITERS; ++i) {
        a = a * 1664525u + 1013904223u;
        b ^= (a >> 13);
        c += (b << 7) | (b >> 25);
        a -= (c ^ i);
        b = (b * 0x85EBCA6Bu) ^ (a >> 16);
    }

    uint32_t mix = a ^ b ^ c ^ seed ^ idx;
    atomicXor(reinterpret_cast<unsigned int *>(sink), mix);
}

static void usage(const char *argv0) {
    fprintf(stderr,
            "Usage: %s [seconds] [device_id]\n"
            "  seconds    Runtime in seconds (default: 30)\n"
            "  device_id  CUDA device index (default: 0)\n",
            argv0);
}

static bool parse_int_arg(const char *s, int *out) {
    if (s == nullptr || *s == '\0') {
        return false;
    }
    errno = 0;
    char *end = nullptr;
    long val = std::strtol(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0' || val < INT_MIN || val > INT_MAX) {
        return false;
    }
    *out = static_cast<int>(val);
    return true;
}

int main(int argc, char **argv) {
    if (argc > 1 && (std::strcmp(argv[1], "-h") == 0 || std::strcmp(argv[1], "--help") == 0)) {
        usage(argv[0]);
        return EXIT_SUCCESS;
    }

    int seconds = 30;
    int device_id = 0;

    if (argc > 1 && (!parse_int_arg(argv[1], &seconds) || seconds <= 0)) {
        fprintf(stderr, "Invalid runtime: %s\n", argv[1]);
        usage(argv[0]);
        return EXIT_FAILURE;
    }
    if (argc > 2 && (!parse_int_arg(argv[2], &device_id) || device_id < 0)) {
        fprintf(stderr, "Invalid device id: %s\n", argv[2]);
        usage(argv[0]);
        return EXIT_FAILURE;
    }

    CUDA_CHECK(cudaSetDevice(device_id));

    cudaDeviceProp prop;
    CUDA_CHECK(cudaGetDeviceProperties(&prop, device_id));

    const int threads = 256;
    const int blocks  = 128 * 32;

    printf("Device %d: %s (%d SMs)\n", device_id, prop.name,
           prop.multiProcessorCount);
    printf("Launch config: %d blocks x %d threads, %u iters/launch\n",
           blocks, threads, ITERS);
    printf("Running INT32 stress for ~%d s. Monitor with: nvidia-smi -l 1\n",
           seconds);

    uint32_t *d_sink = nullptr;
    CUDA_CHECK(cudaMalloc(reinterpret_cast<void **>(&d_sink), sizeof(uint32_t)));
    CUDA_CHECK(cudaMemset(d_sink, 0, sizeof(uint32_t)));

    auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
    uint32_t launch = 0;
    do {
        printf("running kernel...\n");
        stress_kernel<<<blocks, threads>>>(d_sink, launch++);
        CUDA_CHECK(cudaGetLastError());
        CUDA_CHECK(cudaDeviceSynchronize());
    } while (std::chrono::steady_clock::now() < deadline);

    uint32_t h_sink = 0;
    CUDA_CHECK(cudaMemcpy(&h_sink, d_sink, sizeof(uint32_t),
                          cudaMemcpyDeviceToHost));
    CUDA_CHECK(cudaFree(d_sink));

    printf("Done. %u launches completed. checksum=%u\n",
           launch, h_sink);
    return 0;
}
