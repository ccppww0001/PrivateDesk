// 默认只上传合成像素。显式传 --desktop-check 时仅在内存里验证真实桌面首帧。
#include <windows.h>
#include <d3d11.h>
#include <dxgi1_6.h>
#include <wrl/client.h>
#include <ffnvcodec/nvEncodeAPI.h>
#include <cstdint>
#include <cstdio>
#include <fstream>
#include <vector>
#include <cstring>
#include <cmath>
#include <chrono>

using Microsoft::WRL::ComPtr;
#ifndef PD_CAPS_ONLY
extern "C" void* pd_hdr_create(ID3D11Device*, IDXGIOutput*, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, bool, bool);
extern "C" ID3D11Texture2D* pd_hdr_source(void*);
extern "C" int pd_hdr_encode(void*, ID3D11Texture2D*, const uint8_t**, size_t*);
extern "C" bool pd_hdr_bitrate(void*, uint32_t);
extern "C" void pd_hdr_destroy(void*);
#endif

static bool query_av1(ID3D11Device* device) {
    HMODULE dll = LoadLibraryExW(L"nvEncodeAPI64.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!dll) { std::printf("NVENC DLL unavailable\n"); return false; }
    auto create = reinterpret_cast<NVENCSTATUS (NVENCAPI*)(NV_ENCODE_API_FUNCTION_LIST*)>(GetProcAddress(dll, "NvEncodeAPICreateInstance"));
    NV_ENCODE_API_FUNCTION_LIST api{};
    api.version = NV_ENCODE_API_FUNCTION_LIST_VER;
    void* enc = nullptr;
    bool ok = false;
    if (create && create(&api) == NV_ENC_SUCCESS) {
        NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS open{};
        open.version = NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS_VER;
        open.device = device;
        open.deviceType = NV_ENC_DEVICE_TYPE_DIRECTX;
        open.apiVersion = NVENCAPI_VERSION;
        if (api.nvEncOpenEncodeSessionEx(&open, &enc) == NV_ENC_SUCCESS) {
            uint32_t count = 0;
            if (api.nvEncGetEncodeGUIDCount(enc, &count) == NV_ENC_SUCCESS && count) {
                std::vector<GUID> guids(count);
                uint32_t written = 0;
                if (api.nvEncGetEncodeGUIDs(enc, guids.data(), count, &written) == NV_ENC_SUCCESS) {
                    bool av1 = false;
                    for (uint32_t i = 0; i < written; ++i) av1 = av1 || IsEqualGUID(guids[i], NV_ENC_CODEC_AV1_GUID) != 0;
                    NV_ENC_CAPS_PARAM caps{};
                    caps.version = NV_ENC_CAPS_PARAM_VER;
                    caps.capsToQuery = NV_ENC_CAPS_SUPPORT_10BIT_ENCODE;
                    int ten_bit = 0;
                    NVENCSTATUS status = av1 ? api.nvEncGetEncodeCaps(enc, NV_ENC_CODEC_AV1_GUID, &caps, &ten_bit) : NV_ENC_ERR_UNSUPPORTED_DEVICE;
                    std::printf("AV1 codec=%d 10bit_query_status=%d 10bit=%d\n", av1, int(status), ten_bit);
                    ok = av1 && status == NV_ENC_SUCCESS && ten_bit != 0;
                    caps.capsToQuery = NV_ENC_CAPS_SUPPORT_YUV444_ENCODE;
                    int yuv444 = 0;
                    status = api.nvEncGetEncodeCaps(enc, NV_ENC_CODEC_HEVC_GUID, &caps, &yuv444);
                    std::printf("HEVC 4:4:4 query=%d supported=%d\n", int(status), yuv444);
                }
            }
            api.nvEncDestroyEncoder(enc);
        } else std::printf("NVENC session open failed\n");
    } else std::printf("NVENC API initialization failed\n");
    FreeLibrary(dll);
    return ok;
}

#ifndef PD_CAPS_ONLY
// 解码前缀 SEI 的防竞争字节，确认存在完整的主显示器颜色容积消息。
static bool has_mastering_display_sei(const uint8_t* p, size_t n, const DXGI_OUTPUT_DESC1& desc) {
    for (size_t i = 0; i + 6 < n; ++i) {
        if (p[i] != 0 || p[i + 1] != 0 || p[i + 2] != 1 || ((p[i + 3] >> 1) & 63) != 39) continue;
        std::vector<uint8_t> rbsp;
        for (size_t j = i + 5; j < n; ++j) {
            if (j + 2 < n && p[j] == 0 && p[j + 1] == 0 && p[j + 2] == 1) break;
            if (j + 3 < n && p[j] == 0 && p[j + 1] == 0 && p[j + 2] == 0 && p[j + 3] == 1) break;
            if (p[j] == 3 && j >= 2 && p[j - 1] == 0 && p[j - 2] == 0) continue;
            rbsp.push_back(p[j]);
        }
        size_t pos = 0;
        while (pos + 2 <= rbsp.size()) {
            size_t type = 0, size = 0;
            while (pos < rbsp.size() && rbsp[pos] == 255) { type += 255; ++pos; }
            if (pos >= rbsp.size()) break;
            type += rbsp[pos++];
            while (pos < rbsp.size() && rbsp[pos] == 255) { size += 255; ++pos; }
            if (pos >= rbsp.size()) break;
            size += rbsp[pos++];
            if (size > rbsp.size() - pos) break;
            if (type == 137 && size == 24) {
                const float coords[] = { desc.GreenPrimary[0], desc.GreenPrimary[1],
                    desc.BluePrimary[0], desc.BluePrimary[1], desc.RedPrimary[0], desc.RedPrimary[1],
                    desc.WhitePoint[0], desc.WhitePoint[1] };
                for (size_t k = 0; k < 8; ++k) {
                    unsigned value = (unsigned(rbsp[pos + 2*k]) << 8) | rbsp[pos + 2*k + 1];
                    if (std::abs(int(value) - int(std::lround(coords[k] * 50000.0))) > 2) return false;
                }
                auto u32 = [&](size_t off) {
                    return (uint32_t(rbsp[pos+off]) << 24) | (uint32_t(rbsp[pos+off+1]) << 16) |
                           (uint32_t(rbsp[pos+off+2]) << 8) | uint32_t(rbsp[pos+off+3]);
                };
                const auto expected_max = uint32_t(std::lround(desc.MaxLuminance * 10000.0));
                const auto expected_min = uint32_t(std::lround(desc.MinLuminance * 10000.0));
                return std::llabs(int64_t(u32(16)) - expected_max) <= 2 &&
                       std::llabs(int64_t(u32(20)) - expected_min) <= 2;
            }
            pos += size;
        }
    }
    return false;
}
static void inspect_nals(const uint8_t* p, size_t n, bool found[64]) {
    for (size_t i = 0; i + 5 < n; ++i) {
        size_t start = 0;
        if (p[i] == 0 && p[i+1] == 0 && p[i+2] == 1) start = i+3;
        else if (i+6 < n && p[i] == 0 && p[i+1] == 0 && p[i+2] == 0 && p[i+3] == 1) start = i+4;
        if (start) { found[(p[start] >> 1) & 63] = true; i = start + 1; }
    }
}

static int check_desktop(ID3D11Device* device, IDXGIOutput6* output, const DXGI_OUTPUT_DESC1& desc) {
    DXGI_FORMAT formats[] = {DXGI_FORMAT_R16G16B16A16_FLOAT, DXGI_FORMAT_B8G8R8A8_UNORM};
    ComPtr<IDXGIOutputDuplication> dup;
    HRESULT hr = output->DuplicateOutput1(device, 0, 2, formats, &dup);
    if (FAILED(hr)) {
        std::printf("DuplicateOutput1 failed: 0x%08lx\n", hr);
        // 与正式采集器使用相同的后备接口，以下仍严格检查取得的纹理格式。
        if (FAILED(output->DuplicateOutput(device, &dup))) return 20;
    }
    ComPtr<IDXGIResource> frame;
    DXGI_OUTDUPL_FRAME_INFO info{};
    if (FAILED(dup->AcquireNextFrame(2000, &info, &frame))) return 21;
    ComPtr<ID3D11Texture2D> texture;
    if (FAILED(frame.As(&texture))) return 22;
    D3D11_TEXTURE2D_DESC d{};
    texture->GetDesc(&d);
    std::printf("Desktop %ux%u DXGI format=%u\n", d.Width, d.Height, d.Format);
    if (d.Format != DXGI_FORMAT_R16G16B16A16_FLOAT) return 23;
    auto enc = pd_hdr_create(device, output, d.Width, d.Height, 18000, 120, 0, 0, 0, 0, false, false);
    if (!enc) return 24;
    const uint8_t* bytes = nullptr;
    size_t n = 0;
    auto start = std::chrono::steady_clock::now();
    ComPtr<ID3D11Texture2D> input;
    input.Attach(pd_hdr_source(enc));
    ComPtr<ID3D11DeviceContext> ctx;
    device->GetImmediateContext(&ctx);
    ctx->CopyResource(input.Get(), texture.Get());
    if (FAILED(dup->ReleaseFrame())) { pd_hdr_destroy(enc); return 25; }
    int key = pd_hdr_encode(enc, input.Get(), &bytes, &n);
    auto elapsed = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now()-start);
    bool nal[64]{};
    if (key == 1) inspect_nals(bytes, n, nal);
    bool ok = key == 1 && nal[32] && nal[33] && nal[34] && (nal[19] || nal[20])
        && has_mastering_display_sei(bytes, n, desc);
    std::printf("First frame: %.2f ms, headers=%d\n", elapsed.count(), ok);
    texture.Reset();
    frame.Reset();
    bool rate = pd_hdr_bitrate(enc, 12000);
    bool repeat = pd_hdr_encode(enc, nullptr, &bytes, &n) == 0 && n > 0;
    std::printf("Bitrate change=%d, repeat after ReleaseFrame=%d\n", rate, repeat);
    pd_hdr_destroy(enc);
    return ok && rate && repeat ? 0 : 25;
}
#endif

int main(int argc, char** argv) {
    // 对齐 Flutter Windows 启动清单，保证读取的是显示器物理像素。
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    ComPtr<IDXGIFactory1> factory;
    if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) return 1;
    for (UINT ai = 0;; ++ai) {
        ComPtr<IDXGIAdapter1> adapter;
        if (factory->EnumAdapters1(ai, &adapter) == DXGI_ERROR_NOT_FOUND) break;
        DXGI_ADAPTER_DESC1 ad{};
        if (FAILED(adapter->GetDesc1(&ad)) || ad.VendorId != 0x10de) continue;
        ComPtr<ID3D11Device> device;
        ComPtr<ID3D11DeviceContext> context;
        if (FAILED(D3D11CreateDevice(adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr, 0, nullptr, 0,
                                    D3D11_SDK_VERSION, &device, nullptr, &context))) continue;
        bool av1 = query_av1(device.Get());
#ifdef PD_CAPS_ONLY
        return av1 ? 0 : 2;
#else
        (void)av1;
        for (UINT oi = 0;; ++oi) {
            ComPtr<IDXGIOutput> output;
            if (adapter->EnumOutputs(oi, &output) == DXGI_ERROR_NOT_FOUND) break;
            ComPtr<IDXGIOutput6> output6;
            DXGI_OUTPUT_DESC1 desc{};
            if (FAILED(output.As(&output6)) || FAILED(output6->GetDesc1(&desc)) || !desc.AttachedToDesktop ||
                desc.ColorSpace != DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020) continue;
            std::printf("HDR output max luminance %.3f nits\n", desc.MaxLuminance);
            if (argc == 2 && std::strcmp(argv[1], "--desktop-check") == 0)
                return check_desktop(device.Get(), output6.Get(), desc);
            constexpr UINT width = 256, height = 144, fps = 30;
            std::vector<uint16_t> pixels(width * height * 4);
            // 下方灰阶覆盖 0、80、160、320 尼特，可独立解码检查高光是否被截平。
            const uint16_t levels[] = {0x0000, 0x3800, 0x3c00, 0x4000};
            const uint16_t grays[] = {0x0000, 0x3c00, 0x4000, 0x4400};
            for (UINT y = 0; y < height; ++y) for (UINT x = 0; x < width; ++x) {
                auto* px = &pixels[(y * width + x) * 4];
                px[0] = levels[(x / 64) % 4]; px[1] = levels[(y / 36) % 4];
                px[2] = levels[((x / 64) + (y / 36)) % 4]; px[3] = 0x3c00;
                if (y >= 112) px[0] = px[1] = px[2] = grays[x / 64];
            }
            D3D11_TEXTURE2D_DESC td{};
            td.Width = width; td.Height = height; td.MipLevels = 1; td.ArraySize = 1;
            td.Format = DXGI_FORMAT_R16G16B16A16_FLOAT; td.SampleDesc.Count = 1;
            td.Usage = D3D11_USAGE_DEFAULT; td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
            D3D11_SUBRESOURCE_DATA data{}; data.pSysMem = pixels.data(); data.SysMemPitch = width * 8;
            ComPtr<ID3D11Texture2D> texture;
            if (FAILED(device->CreateTexture2D(&td, &data, &texture))) { std::printf("texture creation failed\n"); return 3; }
            const bool sdr = argc > 2 && std::strcmp(argv[2], "sdr") == 0;
            const bool adapt = argc > 2 && std::strcmp(argv[2], "adapt") == 0;
            if (adapt) desc.MaxLuminance = 410;
            void* encoder = pd_hdr_create(device.Get(), output.Get(), width, height, 4000, fps,
                220, adapt ? 140 : 0, adapt ? 410 : 0, adapt ? 600 : 0, sdr, true);
            if (!encoder) { std::printf("encoder creation failed\n"); return 4; }
            const char* path = argc > 1 ? argv[1] : "hdr10-smoke.hevc";
            std::ofstream file(path, std::ios::binary | std::ios::trunc);
            if (!file) { pd_hdr_destroy(encoder); std::printf("cannot open output file\n"); return 5; }
            unsigned keys = 0, deltas = 0; bool all_nals[64]{};
            for (unsigned frame = 0; frame < 120; ++frame) {
                const uint8_t* bytes = nullptr; size_t size = 0;
                int key = pd_hdr_encode(encoder, texture.Get(), &bytes, &size);
                if (key < 0 || !bytes || !size) { std::printf("encode failed at frame %u, status %d\n", frame, key); pd_hdr_destroy(encoder); return 6; }
                bool nals[64]{}; inspect_nals(bytes, size, nals);
                for (int i = 0; i < 64; ++i) all_nals[i] |= nals[i];
                if (key == 1) {
                    ++keys;
                    std::printf("key frame %u, bytes=%zu VPS=%d SPS=%d PPS=%d SEI=%d IDR=%d\n", frame, size, nals[32], nals[33], nals[34], nals[39], nals[19] || nals[20]);
                    if (!(nals[32] && nals[33] && nals[34] && (sdr ? !nals[39] : has_mastering_display_sei(bytes, size, desc)) && (nals[19] || nals[20]))) { pd_hdr_destroy(encoder); return 7; }
                } else if (key == 0) ++deltas;
                else { pd_hdr_destroy(encoder); return 8; }
                file.write(reinterpret_cast<const char*>(bytes), size);
                if (!file) { pd_hdr_destroy(encoder); return 9; }
            }
            pd_hdr_destroy(encoder); file.close();
            std::printf("encoded 120 synthetic frames: key=%u delta=%u VPS=%d SPS=%d PPS=%d SEI=%d; output=%s\n", keys, deltas, all_nals[32], all_nals[33], all_nals[34], all_nals[39], path);
            return keys && deltas && file ? 0 : 10;
        }
        std::printf("No attached HDR output on NVIDIA adapter\n");
        return 11;
#endif
    }
    std::printf("No NVIDIA Direct3D 11 adapter\n");
    return 12;
}
