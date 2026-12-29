// 仅用于 Windows 显存采集。编码会话和桌面复制共用同一台 Direct3D 设备。
#define NOMINMAX
#include <windows.h>
#include <d3d11.h>
#include <d3dcompiler.h>
#include <dxgi1_6.h>
#include <wrl/client.h>
#include <ffnvcodec/nvEncodeAPI.h>
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <memory>
#include <vector>

namespace {
using Microsoft::WRL::ComPtr;

// Windows scRGB 的 1.0 对应 80 尼特。先在线性光下转换色域，再按 ST 2084 编码。
// 分两次写入 P010 平面，避免同时绑定同一视频资源的两个可写视图。
constexpr char shader[] = R"(
Texture2D<float4> src : register(t0);
RWTexture2D<uint> yplane : register(u0);
RWTexture2D<uint2> uvplane : register(u1);
// 线性光下按最大通道等比调节，避免逐通道压缩把蓝紫色推向不同色相。
float3 videoRGB(uint2 p) {
    float3 rgb = src.Load(int3(p, 0)).rgb;
#if SDR
    float3 v = saturate(rgb * (80.0 / WHITE));
    return lerp(4.5*v, 1.099*pow(v, 0.45)-0.099, step(0.018, v));
#elif ADAPT
    float level = max(max(rgb.r, rgb.g), rgb.b)*80.0;
    float mapped = level * (PAPER / WHITE);
    if (level > WHITE) {
        mapped = PAPER + (TARGET-PAPER)*saturate((level-WHITE)/max(1.0, PEAK-WHITE));
    }
    if (level > 0) rgb *= mapped / level;
#endif
    float3 wide = mul(float3x3(0.627404,0.329283,0.043313,
                                0.069097,0.919540,0.011363,
                                0.016391,0.088013,0.895596), rgb);
    float3 l = pow(saturate(wide * (80.0 / 10000.0)), 2610.0 / 16384.0);
    return pow((3424.0/4096.0 + (2413.0/128.0)*l) /
                (1.0 + (2392.0/128.0)*l), 2523.0 / 32.0);
}
float luma(float3 rgb) { return dot(rgb, SDR ? float3(0.2126,0.7152,0.0722) : float3(0.2627,0.6780,0.0593)); }
[numthreads(8,8,1)]
void writeY(uint3 id:SV_DispatchThreadID) {
    uint w,h; src.GetDimensions(w,h);
    if (id.x >= w || id.y >= h) return;
    yplane[id.xy] = (uint)round(64.0 + 876.0*luma(videoRGB(id.xy))) << 6;
}
[numthreads(8,8,1)]
void writeUV(uint3 id:SV_DispatchThreadID) {
    uint w,h; src.GetDimensions(w,h);
    uint2 p = id.xy * 2;
    if (p.x >= w || p.y >= h) return;
    float3 rgb = (videoRGB(p)+videoRGB(p+uint2(1,0))+videoRGB(p+uint2(0,1))+videoRGB(p+uint2(1,1))) * 0.25;
    float2 uv = (rgb.br - luma(rgb)) / (SDR ? float2(1.8556,1.5748) : float2(1.8814,1.4746));
    uvplane[id.xy] = (uint2)round(512.0 + 896.0*uv) << 6;
}
)";

struct Session {
    HMODULE dll = nullptr;
    NV_ENCODE_API_FUNCTION_LIST api{};
    void* enc = nullptr;
    NV_ENC_REGISTERED_PTR reg = nullptr;
    NV_ENC_OUTPUT_PTR bitstream = nullptr;
    ComPtr<IDXGIOutput6> output;
    ComPtr<ID3D11DeviceContext> ctx;
    ComPtr<ID3D11Texture2D> source, p010;
    ComPtr<ID3D11ShaderResourceView> view;
    ComPtr<ID3D11ComputeShader> cs[2];
    ComPtr<ID3D11UnorderedAccessView> plane[2];
    uint32_t w, h, gop, index = 0;
    bool sdr = false, detail = false;
    float white = 0, paper = 0, peak = 0, target = 0;
    uint8_t mastering[24]{};
    std::vector<uint8_t> encoded;
    NV_ENC_CONFIG config{};
    NV_ENC_INITIALIZE_PARAMS init{};

    ~Session() {
        if (bitstream) api.nvEncDestroyBitstreamBuffer(enc, bitstream);
        if (reg) api.nvEncUnregisterResource(enc, reg);
        if (enc) api.nvEncDestroyEncoder(enc);
        if (dll) FreeLibrary(dll);
    }

    bool read_display() {
        DXGI_OUTPUT_DESC1 d{};
        if (FAILED(output->GetDesc1(&d)) || !d.AttachedToDesktop ||
            d.ColorSpace != DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020 ||
            !(d.MaxLuminance > d.MinLuminance && d.MinLuminance >= 0 && d.MaxLuminance <= 10000))
            return false;
        // ST 2086 的原色顺序是绿、蓝、红。描述桌面目标显示器，不臆测内容峰值。
        auto p = mastering;
        auto put16 = [&](uint32_t n) { *p++ = uint8_t(n >> 8); *p++ = uint8_t(n); };
        for (const float* xy : {d.GreenPrimary, d.BluePrimary, d.RedPrimary, d.WhitePoint}) {
            for (int i = 0; i < 2; ++i) {
                if (!(xy[i] > 0 && xy[i] <= 1)) return false;
                put16(uint32_t(std::round(xy[i] * 50000)));
            }
        }
        if (!peak) peak = d.MaxLuminance;
        for (float nits : {peak, d.MinLuminance}) {
            auto n = uint32_t(std::round(nits * 10000));
            put16(n >> 16);
            put16(n);
        }
        return true;
    }

    bool setup(ID3D11Device* dev, IDXGIOutput* monitor, uint32_t width, uint32_t height,
               uint32_t kbps, uint32_t fps) {
        if (!dev || !monitor || !width || !height || ((width | height) & 1) ||
            !fps || fps > 240 || FAILED(monitor->QueryInterface(IID_PPV_ARGS(&output))) ||
            !read_display()) return false;
        w = width; h = height; gop = fps * 2;
        dev->GetImmediateContext(&ctx);
        D3D11_TEXTURE2D_DESC desc{};
        desc.Width = w; desc.Height = h; desc.MipLevels = desc.ArraySize = desc.SampleDesc.Count = 1;
        desc.Format = DXGI_FORMAT_R16G16B16A16_FLOAT;
        desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
        if (FAILED(dev->CreateTexture2D(&desc, nullptr, &source)) ||
            FAILED(dev->CreateShaderResourceView(source.Get(), nullptr, &view))) return false;
        desc.Format = DXGI_FORMAT_P010;
        desc.BindFlags = D3D11_BIND_UNORDERED_ACCESS;
        if (FAILED(dev->CreateTexture2D(&desc, nullptr, &p010))) return false;
        if (sdr && !white) return false;
        if (!paper) paper = white;
        if (!target) target = peak;
        const bool adapt = !sdr && white > 0 && peak > white && target > paper &&
                           (paper != white || target != peak);
        // 常量随会话编译，原始模式不增加逐像素分支。
        char values[4][32];
        const float levels[] = {white, paper, peak, target};
        for (int j=0; j<4; ++j) std::snprintf(values[j], 32, "%u.0", unsigned(std::round(levels[j])));
        D3D_SHADER_MACRO macros[] = {{"SDR", sdr ? "1" : "0"}, {"ADAPT", adapt ? "1" : "0"},
            {"WHITE", values[0]}, {"PAPER", values[1]}, {"PEAK", values[2]}, {"TARGET", values[3]}, {nullptr,nullptr}};
        for (int i = 0; i < 2; ++i) {
            D3D11_UNORDERED_ACCESS_VIEW_DESC u{};
            u.ViewDimension = D3D11_UAV_DIMENSION_TEXTURE2D;
            u.Format = i ? DXGI_FORMAT_R16G16_UINT : DXGI_FORMAT_R16_UINT;
            ComPtr<ID3DBlob> code, errors;
            if (FAILED(dev->CreateUnorderedAccessView(p010.Get(), &u, &plane[i])) ||
                FAILED(D3DCompile(shader, sizeof(shader)-1, nullptr, macros, nullptr,
                                  i ? "writeUV" : "writeY", "cs_5_0", 0, 0, &code, &errors)) ||
                FAILED(dev->CreateComputeShader(code->GetBufferPointer(), code->GetBufferSize(),
                                                nullptr, &cs[i]))) return false;
        }
        dll = LoadLibraryExW(L"nvEncodeAPI64.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
        if (!dll) return false;
        auto create = reinterpret_cast<decltype(&NvEncodeAPICreateInstance)>(
            GetProcAddress(dll, "NvEncodeAPICreateInstance"));
        api.version = NV_ENCODE_API_FUNCTION_LIST_VER;
        if (!create || create(&api)) return false;
        NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS open{};
        open.version = NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS_VER;
        open.deviceType = NV_ENC_DEVICE_TYPE_DIRECTX;
        open.device = dev;
        open.apiVersion = NVENCAPI_VERSION;
        if (api.nvEncOpenEncodeSessionEx(&open, &enc)) return false;
        NV_ENC_CAPS_PARAM caps{};
        caps.version = NV_ENC_CAPS_PARAM_VER;
        caps.capsToQuery = NV_ENC_CAPS_SUPPORT_10BIT_ENCODE;
        int ten = 0;
        if (api.nvEncGetEncodeCaps(enc, NV_ENC_CODEC_HEVC_GUID, &caps, &ten) || !ten) return false;
        init.version = NV_ENC_INITIALIZE_PARAMS_VER;
        init.encodeGUID = NV_ENC_CODEC_HEVC_GUID;
        // 高帧率时优先缩短同步编码时间，普通会话保留原画质预设。
        init.presetGUID = fps >= 90 ? (detail ? NV_ENC_PRESET_P2_GUID : NV_ENC_PRESET_P1_GUID) : NV_ENC_PRESET_P3_GUID;
        init.tuningInfo = NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY;
        init.encodeWidth = init.darWidth = w;
        init.encodeHeight = init.darHeight = h;
        init.frameRateNum = fps; init.frameRateDen = 1; init.enablePTD = 1;
        NV_ENC_PRESET_CONFIG preset{};
        preset.version = NV_ENC_PRESET_CONFIG_VER;
        preset.presetCfg.version = NV_ENC_CONFIG_VER;
        if (api.nvEncGetEncodePresetConfigEx(enc, init.encodeGUID, init.presetGUID,
                                             init.tuningInfo, &preset)) return false;
        config = preset.presetCfg;
        config.profileGUID = NV_ENC_HEVC_PROFILE_MAIN10_GUID;
        config.gopLength = gop;
        config.frameIntervalP = 1;
        auto& rc = config.rcParams;
        rc.rateControlMode = NV_ENC_PARAMS_RC_CBR;
        rc.averageBitRate = rc.maxBitRate = kbps * 1000;
        rc.enableLookahead = 0; rc.zeroReorderDelay = 1;
        auto& hevc = config.encodeCodecConfig.hevcConfig;
        hevc.pixelBitDepthMinus8 = 2; hevc.chromaFormatIDC = 1;
        hevc.repeatSPSPPS = 1; hevc.idrPeriod = gop;
        auto& vui = hevc.hevcVUIParameters;
        vui.videoSignalTypePresentFlag = vui.colourDescriptionPresentFlag = 1;
        vui.videoFormat = NV_ENC_VUI_VIDEO_FORMAT_UNSPECIFIED; vui.videoFullRangeFlag = 0;
        vui.colourPrimaries = sdr ? NV_ENC_VUI_COLOR_PRIMARIES_BT709 : NV_ENC_VUI_COLOR_PRIMARIES_BT2020;
        vui.transferCharacteristics = sdr ? NV_ENC_VUI_TRANSFER_CHARACTERISTIC_BT709 : NV_ENC_VUI_TRANSFER_CHARACTERISTIC_SMPTE2084;
        vui.colourMatrix = sdr ? NV_ENC_VUI_MATRIX_COEFFS_BT709 : NV_ENC_VUI_MATRIX_COEFFS_BT2020_NCL;
        vui.chromaSampleLocationFlag = 1;
        vui.chromaSampleLocationTop = vui.chromaSampleLocationBot = 1;
        init.encodeConfig = &config;
        if (api.nvEncInitializeEncoder(enc, &init)) return false;
        NV_ENC_REGISTER_RESOURCE r{};
        r.version = NV_ENC_REGISTER_RESOURCE_VER;
        r.resourceType = NV_ENC_INPUT_RESOURCE_TYPE_DIRECTX;
        r.resourceToRegister = p010.Get();
        r.width = w; r.height = h;
        r.bufferFormat = NV_ENC_BUFFER_FORMAT_YUV420_10BIT;
        if (api.nvEncRegisterResource(enc, &r)) return false;
        reg = r.registeredResource;
        NV_ENC_CREATE_BITSTREAM_BUFFER b{};
        b.version = NV_ENC_CREATE_BITSTREAM_BUFFER_VER;
        if (api.nvEncCreateBitstreamBuffer(enc, &b)) return false;
        bitstream = b.bitstreamBuffer;
        return true;
    }

    int encode(ID3D11Texture2D* frame, const uint8_t** out, size_t* len) {
        if (index % gop == 0 && !read_display()) return -1;
        if (frame) {
            D3D11_TEXTURE2D_DESC d{};
            frame->GetDesc(&d);
            if (d.Format != DXGI_FORMAT_R16G16B16A16_FLOAT || d.Width != w || d.Height != h) return -2;
            if (frame != source.Get()) ctx->CopyResource(source.Get(), frame);
            ctx->CSSetShaderResources(0, 1, view.GetAddressOf());
            for (UINT i = 0; i < 2; ++i) {
                ctx->CSSetShader(cs[i].Get(), nullptr, 0);
                ctx->CSSetUnorderedAccessViews(i, 1, plane[i].GetAddressOf(), nullptr);
                UINT tile = 8 << i;
                ctx->Dispatch((w+tile-1)/tile, (h+tile-1)/tile, 1);
                ID3D11UnorderedAccessView* empty = nullptr;
                ctx->CSSetUnorderedAccessViews(i, 1, &empty, nullptr);
            }
            ID3D11ShaderResourceView* empty = nullptr;
            ctx->CSSetShaderResources(0, 1, &empty);
            ctx->CSSetShader(nullptr, nullptr, 0);
        } else if (!index) return -3; // 静止画面复用上一次 P010，绝不引用已归还的桌面纹理。
        NV_ENC_MAP_INPUT_RESOURCE map{};
        map.version = NV_ENC_MAP_INPUT_RESOURCE_VER;
        map.registeredResource = reg;
        if (api.nvEncMapInputResource(enc, &map)) return -4;
        NV_ENC_PIC_PARAMS pic{};
        pic.version = NV_ENC_PIC_PARAMS_VER;
        pic.inputBuffer = map.mappedResource;
        pic.bufferFmt = NV_ENC_BUFFER_FORMAT_YUV420_10BIT;
        pic.inputWidth = w; pic.inputHeight = h;
        pic.pictureStruct = NV_ENC_PIC_STRUCT_FRAME;
        pic.outputBitstream = bitstream;
        pic.inputTimeStamp = index;
        NV_ENC_SEI_PAYLOAD sei{24, 137, mastering};
        if (index % gop == 0) {
            pic.encodePicFlags = NV_ENC_PIC_FLAG_FORCEIDR | NV_ENC_PIC_FLAG_OUTPUT_SPSPPS;
            if (!sdr) {
                pic.codecPicParams.hevcPicParams.seiPayloadArray = &sei;
                pic.codecPicParams.hevcPicParams.seiPayloadArrayCnt = 1;
            }
        }
        auto result = api.nvEncEncodePicture(enc, &pic);
        NV_ENC_LOCK_BITSTREAM lock{};
        lock.version = NV_ENC_LOCK_BITSTREAM_VER;
        lock.outputBitstream = bitstream;
        if (!result) result = api.nvEncLockBitstream(enc, &lock);
        if (!result) {
            auto data = static_cast<const uint8_t*>(lock.bitstreamBufferPtr);
            encoded.assign(data, data + lock.bitstreamSizeInBytes);
            result = api.nvEncUnlockBitstream(enc, bitstream);
        }
        if (api.nvEncUnmapInputResource(enc, map.mappedResource) || result || encoded.empty()) return -5;
        ++index;
        *out = encoded.data(); *len = encoded.size();
        return lock.pictureType == NV_ENC_PIC_TYPE_IDR ? 1 : 0;
    }
};
}

extern "C" void* pd_hdr_create(ID3D11Device* dev, IDXGIOutput* output, uint32_t w,
                              uint32_t h, uint32_t kbps, uint32_t fps,
                              uint32_t white, uint32_t paper, uint32_t peak, uint32_t target,
                              bool sdr, bool detail) noexcept {
    try {
        auto s = std::make_unique<Session>();
        s->sdr = sdr;
        s->detail = detail;
        s->white = white;
        if (paper >= 80 && paper <= 300) s->paper = paper;
        if (peak >= 250 && peak <= 4000) s->peak = peak;
        if (target >= 250 && target <= 4000) s->target = target;
        if (s->setup(dev, output, w, h, kbps, fps)) return s.release();
    } catch (...) {}
    return nullptr;
}
// 采集器独立持有输入纹理引用，复制完成后即可归还桌面帧。
extern "C" ID3D11Texture2D* pd_hdr_source(void* state) noexcept {
    auto* texture = static_cast<Session*>(state)->source.Get();
    texture->AddRef();
    return texture;
}

extern "C" int pd_hdr_encode(void* state, ID3D11Texture2D* frame,
                            const uint8_t** out, size_t* len) noexcept {
    try { return static_cast<Session*>(state)->encode(frame, out, len); }
    catch (...) { return -6; }
}
extern "C" bool pd_hdr_bitrate(void* state, uint32_t kbps) noexcept {
    auto& s = *static_cast<Session*>(state);
    auto next = s.config;
    next.rcParams.averageBitRate = next.rcParams.maxBitRate = kbps * 1000;
    NV_ENC_RECONFIGURE_PARAMS params{};
    params.version = NV_ENC_RECONFIGURE_PARAMS_VER;
    params.reInitEncodeParams = s.init;
    params.reInitEncodeParams.encodeConfig = &next;
    if (s.api.nvEncReconfigureEncoder(s.enc, &params)) return false;
    s.config = next;
    return true;
}
extern "C" void pd_hdr_destroy(void* state) noexcept { delete static_cast<Session*>(state); }
