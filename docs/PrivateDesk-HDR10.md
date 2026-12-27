# PrivateDesk 从 Windows 到 Android 的 HDR10 传输

## 高帧率与切屏验证

Windows 目标达到每秒 90 帧时，十位编码使用偏重速度的 NVIDIA P1 预设，同码率下细节可能有所下降。高帧率取帧时先复制到编码器独立持有的浮点输入纹理，再归还桌面帧。普通帧率保留 P3 预设。检查日志中实际采集、编码耗时与发送帧率，分开评估操作延迟。

Android 在质量监测显示项中可选择中文、英文、横向或纵向。低延迟“已请求（未确认）”表示系统未声明支持，客户端已发出请求，驱动实际状态未知。切屏时等待新的 H.265 关键帧，辅助软件画布失败不再覆盖原生解码器已接受的帧。

验收时在高动态范围屏幕、普通屏幕和原屏幕之间来回切换，观察 H.265 选项、网络接收和实际解码输出。普通屏幕允许继续使用八位 H.265。另测手动选择 H.264 及禁用硬解后的软件回退。

本次改动在 RustDesk 1.5.5 的触控、全屏、质量监测与 Windows 帧调度定制基础上，增加采用十位高效视频编码（HEVC Main 10）的高动态范围传输。应用版本号保持原值，使用配套的两个安装目录或安装包识别这次构建。无需杜比视界。

## 连接与检查

1. 完整解压 Windows 压缩包。由解压目录的 `rustdesk.exe --server` 处理被控连接。已有服务在运行时先确认进程路径，避免把安装版处理的连接当作测试结果。使用已开启高动态范围的显示器，保留 DirectX 采集和硬件编解码。
2. Android 安装配套的 64 位安装包，通过连接页进入 Windows 桌面。保留“硬件低延迟解码”，编码选择自动或 H.265。启动阶段先显示普通视频，画布尺寸就绪后再通告能力。
3. 在会话画质菜单打开“显示质量监测”，展开“质量监测显示项”，勾选“高动态范围”“编码格式”“解码器”和“纹理取用”。系统报告的刷新率、硬件输出帧率和实际显示帧率分别观察。
4. 让桌面持续变化，观察 Windows 日志与下表各项。再切换到普通显示器或关闭硬件低延迟解码，验证画面回到标准动态范围。切换后核对触控落点、光标、缩放、工具栏和沉浸模式。

| 证据 | 可以确认的事实 |
| --- | --- |
| 屏幕、解码器支持 HDR10 | 当前显示设备和解码器的能力声明 |
| Windows 日志含 `HDR10 Main10 keyframe verified` | 已输出通过参数检查的十位关键帧 |
| 码流显示 10 位、4:2:0 和主显示器元数据 | Android 已核对关键帧头部、视频参数和静态元数据 |
| 解码输出显示 BT.2020、PQ 和有限范围 | 系统解码器返回的色域、感知量化传递函数和范围一致。私有表面格式的位深显示为未报告 |
| SurfaceView 已收到渲染回调 | 原生显示表面收到了系统的帧渲染回调。屏幕合成、亮度和色准需真机核查 |

## 实现和回退

- 控制端在原有解码能力消息中增加 `private_desk_hdr10`，视频消息同名字段标识逐帧传输模式。两处使用独立消息内的字段号 1001，默认值为关闭。只有全部观看端都声明就绪，且会话选中 H.265 显存编码时才尝试切换。录屏、摄像头、旋转的 Windows 输出、缺少对应硬件能力和旧版客户端沿用普通路径。
- [Windows 采集](../libs/scrap/src/dxgi/mod.rs) 在标准动态范围归一化前保留半精度浮点 scRGB 纹理。[着色器与编码器](../libs/scrap/src/dxgi/hdr10.cpp) 按 scRGB 的 1.0 对应 80 尼特转换至线性 BT.2020，再应用 ST 2084 感知量化，输出有限范围的 P010。亮度使用 64 至 940，色度使用 64 至 960，按 2 × 2 像素平均后居中采样。十位有效值位于每个十六位分量的高十位。
- 本次支持同一块 NVIDIA 显卡上的 Direct3D 11 采集和硬件编码。使用项目固定的 ffnvcodec 头文件和系统驱动，关闭前向分析和双向预测重排。关键帧重复参数集，视频可用性信息中的原色、传递函数和矩阵分别为 9、16、9。主显示器静态元数据取自当前输出的原色、白点和亮度。最大内容亮度和最大帧平均亮度需要内容测量，本次留空。AV1 已查询十位硬件编码能力，当前高动态范围协商使用 HEVC。
- [码流校验器](../libs/scrap/src/common/hdr10_stream.rs) 检查 Annex B 参数集关联、十位色深、4:2:0、色彩字段、主显示器元数据和独立刷新切片头。完整解码由接收端执行。设备支持能力、编码器配置均不足以单独证明码流状态。
- [Android 解码器](../flutter/android/app/src/main/kotlin/com/carriez/flutter_hbb/PrivateDeskDecoder.kt) 要求 Android 8 或更新系统、屏幕支持 HDR10、硬件解码器声明相应档次并支持画面尺寸。通过 MediaCodec 配置输出色彩，保留关键帧中的静态元数据。原生 SurfaceView 使用 Flutter 混合合成，沿用现有画布几何、触控和工具栏。普通视频保留纹理或软件解码。
- 显示器或编码会话初始化失败时保留普通编码器。关键帧校验失败、原生表面创建失败、解码输出色彩不符或解码异常时撤销能力，重新协商普通视频。若设备仅声明普通 Main 10，或未返回所需色彩字段，采用保守回退。切换后如需重试，可退出并重新连接。

## 可复现检查

在 Visual Studio 的 x64 开发人员命令行中从仓库根目录运行。包含路径指向项目固定的 ffnvcodec 12.1.14.0 开发头文件所在目录。独立测试程序写入临时目录，默认使用合成色块。`--desktop-check` 在内存中采集当前高动态范围桌面首帧，释放桌面帧后再验证动态码率和静态重复帧。

```bat
set "SRC=%CD%\libs\scrap\src\dxgi"
pushd "%TEMP%"
cl /nologo /std:c++17 /EHsc /utf-8 /O2 /I"%VCPKG_ROOT%\installed\x64-windows-static\include" "%SRC%\hdr10.cpp" "%SRC%\hdr10_smoke.cpp" user32.lib dxgi.lib d3d11.lib d3dcompiler.lib /Fe:hdr10-smoke.exe
hdr10-smoke.exe synthetic.hevc
hdr10-smoke.exe --desktop-check
ffprobe -v error -count_frames -show_streams synthetic.hevc
popd
```

独立解析测试可用 `rustc --edition 2018 --test libs/scrap/src/common/hdr10_stream.rs -o "%TEMP%\hdr10-tests.exe"` 编译后执行。界面测试在 Flutter 目录中使用匹配当前接口的桥接文件，执行 `flutter test test/android_direct_touch_test.dart test/android_quality_monitor_test.dart`。完整版本需要重新构建 Android 原生库和 Windows 原生库，Windows 构建开启 `hwcodec` 和 `vram`。

## 本次验证记录

2026 年 12 月 27 日，Windows 本机的 GeForce RTX 4070 Laptop 显卡和 2560 × 1440 桌面通过浮点采集、十位编码、真实关键帧内存校验、动态码率和重复帧检查。显示器报告峰值为 343.7483 尼特。独立解码工具读取合成视频共 120 帧，其中两个关键帧均通过应用校验器。灰阶 0、80、160、320 尼特的十位亮度码值分别为 64、490、551、615。

Windows 可执行程序已从解压目录启动并载入对应原生库，启动检查使用 `--no-server`。Android 在只读模拟器上完成上一版覆盖安装、冷启动和应用连接页的本机协议回放。普通低延迟 H.265 与 VP9 均有画面，未协商的高动态范围帧被忽略，随后的普通帧正常显示。该模拟器没有高动态范围显示能力。手机和平板上的真实双端协商、MediaCodec 输出格式、SurfaceView 合成、触控叠层、色阶及连续高帧率均待实测。

技术依据包括 [RustDesk 浮点采集与标准动态范围归一化](https://github.com/rustdesk/rustdesk/pull/16033)、[Android 高动态范围播放指南](https://developer.android.com/media/grow/hdr-playback) 和 [NVIDIA 硬件编码开发指南](https://docs.nvidia.com/video-technologies/video-codec-sdk/13.0/nvenc-video-encoder-api-prog-guide/index.html)。
