# 从当前源码构建 PrivateDesk

## 从空仓库开始

保留 `.github`、`.gitmodules`、`LICENCE` 和 `libs/hbb_common` 的子模块引用。普通源码压缩包通常缺少子模块内容，使用 Git 克隆时加上 `--recurse-submodules`。在已有工作副本中可运行以下命令。

```sh
git submodule update --init --recursive
git submodule status --recursive
```

把工作流放到默认分支。在 GitHub 的 Actions 页面选择下列工作流并点击 Run workflow。构建 Android 与 Windows 的通用入口都使用同一次运行内的桥接文件，首次构建不需要提供历史运行编号或个人访问令牌。

| 目标 | 工作流 | 首次构建 | 下载内容 |
| --- | --- | --- | --- |
| Windows x64 | [PrivateDesk Windows x64](../.github/workflows/privatedesk-windows.yml) | 选定源码分支，直接运行 | 下载 PrivateDesk-windows-x64，解压完整目录后启动 rustdesk.exe |
| 安卓 arm64 | [PrivateDesk Android arm64](../.github/workflows/privatedesk-android.yml) | bridge_run 与 native_run 都留空 | 下载 PrivateDesk-android-arm64，内有测试安装包和校验清单 |

两端都调用[共用桥接工作流](../.github/workflows/bridge.yml)。Windows 在桥接任务成功后下载同次运行的 bridge-artifact。安卓依次完成桥接、原生库、手势与质量监测测试、安装包验证。安卓可选的历史运行编号仅用于本仓库内兼容提交的增量构建。修改协议、原生核心或接口后，优先留空执行完整构建。

工作流仍需联网下载上游源码、构建工具和依赖。下载失败时先核对失败步骤、运行平台和依赖地址。工作流不会自动创建发布版本。

## 测试和签名

安卓构建生成测试签名，供独立测试设备使用。正式用户请使用发布页的同签名更新包。签名材料仅保存在发布者本地。为避免覆盖用户数据，先核对应用标识与证书摘要，证书不一致时请换用独立测试环境。

已准备好桥接文件和 Flutter 依赖时，在 flutter 目录运行以下测试。

```sh
flutter test test/android_direct_touch_test.dart test/android_quality_monitor_test.dart
```

连接 Windows 后，分别检查触屏模式下的长按右键拖动、鼠标模式下的长按左键拖动、双指滚动与捏合。滚动结束时先抬一指，确认没有额外点击。高动态范围验收见[桌面色彩说明](PrivateDesk-HDR10.md)。

## 发布前隐私检查

[源码扫描](../.github/workflows/privatedesk-privacy.yml)在主分支推送和合并请求时执行，使用校验过的 Gitleaks 程序，仅授予源码读取权限。[规则](../.gitleaks.toml)保留默认检测，只对上游示例所在文件的已知测试值设置例外。提交前请检查 Git 作者和提交者邮箱，公开提交可使用 GitHub 提供的隐私邮箱。源码扫描不会替代 Git 元数据审查。

安卓构建时使用不含个人标识的工作目录。单独构建 Windows 安装器时，在启动 Rust 编译前为用户目录和工作目录设置路径重映射。以下示例在新的 PowerShell 会话中运行，结束后关闭该会话。

```powershell
$env:CARGO_ENCODED_RUSTFLAGS = @(
  "--remap-path-prefix=$HOME=/build",
  "--remap-path-prefix=$PWD=/src"
) -join [char]31
```

对自己构建的产物运行[本地检查工具](../res/check_release_privacy.py)。将示例文件名换成实际路径。

```sh
python res/check_release_privacy.py app.apk windows-install.exe windows.zip
```

工具检查当前用户主目录、已设置的 Git 作者及提交者邮箱环境变量，以及可选的 PRIVATE_DESK_LOCAL_MARKER。扫描安卓安装包和便携压缩包时会逐项解压。对自解压安装器只检查外壳可见字符串，发布时还应核对其内含文件与便携包一致。命中或无法读取文件时返回非零退出码。仅检查可信的本地构建产物。

最后计算最终签名文件的 SHA-256 摘要，再逐项核对发布页。若为已发布版本更新包装程序，写明变更，并同步更新校验清单。
