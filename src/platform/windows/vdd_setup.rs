//! 只从受保护的暂存目录执行随客户端编译的脚本，避免提升权限后加载解压目录中的代码。
use super::{
    installer_files::ProtectedInstallFile,
    installer_handoff::{directory, InstallCommands},
    installer_shell::{get_system_executable, path_for_cmd_environment},
    ResultType,
};
use std::path::Path;

const ARCHIVE: &str = "VirtualDisplayDriver-x64.Driver.Only.zip";
const DIGEST: &str = "9238068c6288e05445381e7bfb111d71e1a554d44f5f9293d5156d181c83c066";

pub(super) fn bundled() -> bool {
    std::env::current_exe()
        .ok()
        .and_then(|exe| {
            exe.parent()
                .map(|dir| dir.join("vdd").join(ARCHIVE).is_file())
        })
        .unwrap_or(false)
}

fn stage(cmd: &mut InstallCommands, name: &str, file: ProtectedInstallFile) -> ResultType<()> {
    let src = path_for_cmd_environment(file.path())?;
    cmd.script.push_str(&format!(
        "\r\ncopy /B /Y \"{src}\" \"%RUSTDESK_OUTPUT_DIR%\\{name}\" > nul || exit /b 1"
    ));
    cmd.files.push(file);
    Ok(())
}

pub(super) fn append(cmd: &mut InstallCommands, remove: bool) -> ResultType<()> {
    let installed = Path::new(r"C:\Program Files\PrivateDeskVdd\device.txt").is_file();
    if installed != remove {
        return Ok(());
    }
    let scripts: &[(&str, &[u8])] = &[
        (
            "install.ps1",
            include_bytes!("../../../res/vdd/install.ps1"),
        ),
        (
            "control.ps1",
            include_bytes!("../../../res/vdd/control.ps1"),
        ),
        (
            "DisplaySetup.cs",
            include_bytes!("../../../res/vdd/DisplaySetup.cs"),
        ),
    ];
    for &(name, bytes) in scripts {
        let file = ProtectedInstallFile::new(&directory::path()?.with_extension("tmp"), bytes)?;
        stage(cmd, name, file)?;
    }
    if !remove {
        let zip = std::env::current_exe()?.with_file_name("vdd").join(ARCHIVE);
        stage(
            cmd,
            ARCHIVE,
            ProtectedInstallFile::copy_verified(&zip, DIGEST)?,
        )?;
    }
    let ps = get_system_executable(r"WindowsPowerShell\v1.0\powershell.exe")?;
    let ps = path_for_cmd_environment(&ps)?;
    let arg = if remove { " -Remove" } else { "" };
    cmd.script.push_str(&format!(
        "\r\n\"{ps}\" -NoProfile -NonInteractive -File \"%RUSTDESK_OUTPUT_DIR%\\install.ps1\"{arg}\r\n"
    ));
    Ok(())
}
