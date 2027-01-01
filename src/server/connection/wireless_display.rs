use super::{
    display_service,
    virtual_display_manager::{self, wireless::Lease},
    Connection, CursorPosition, Message, PeerInfo, NAME_POS,
};
use hbb_common::{bail, tokio::task::spawn_blocking, ResultType};
use serde_derive::Deserialize;
use serde_json::{json, Value};

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "lowercase", deny_unknown_fields)]
enum Request {
    Open {
        #[serde(default)]
        width: u32,
        #[serde(default)]
        height: u32,
        #[serde(default)]
        hz: u32,
    },
    Configure {
        width: u32,
        height: u32,
        hz: u32,
        dpi: u32,
    },
    Scale {
        dpi: u32,
    },
    Status,
    Close,
}

fn execute(
    lease: &mut Option<Lease>,
    command: Request,
    allowed: bool,
    owner: i32,
) -> ResultType<()> {
    // 权限撤销后仍允许会话释放自己创建的副屏，设备名和索引始终由主机确定。
    if matches!(command, Request::Close) {
        if let Some(screen) = lease.as_mut() {
            screen.detach()?;
        }
        *lease = None;
        return Ok(());
    }
    if !allowed {
        bail!("Wireless display requires an encrypted session with keyboard and mouse control.");
    }
    match command {
        Request::Open { width, height, hz } if lease.is_none() => {
            *lease = Some(Lease::open((width, height, hz), owner)?);
        }
        Request::Scale { dpi } => {
            let Some(screen) = lease.as_mut() else {
                bail!("Open a wireless display first.")
            };
            screen.set_scale(dpi)?;
        }
        Request::Configure {
            width,
            height,
            hz,
            dpi,
        } => {
            let Some(screen) = lease.as_mut() else {
                bail!("Open a wireless display first.")
            };
            let result = screen.configure(width, height, hz, dpi);
            if screen.detached() {
                *lease = None;
            }
            result?;
        }
        _ => {}
    }
    Ok(())
}

fn snapshot(
    lease: Option<&Lease>,
    action: &str,
    mut error: Option<String>,
) -> ResultType<PeerInfo> {
    let all = display_service::try_get_displays()?;
    let primary = display_service::get_primary_2(&all);
    let displays = display_service::update_sync_displays(&all);
    let mut state = json!({});
    if let Some(screen) = lease {
        match screen.describe() {
            Ok(detail) => state = detail,
            Err(err) => {
                error.get_or_insert_with(|| err.to_string());
            }
        }
    }
    let index = lease.and_then(|screen| {
        displays
            .iter()
            .position(|d| d.online && screen.matches(&d.name))
    });
    if lease.is_some() && index.is_none() && error.is_none() {
        error = Some("Display capture is not ready. Refresh the display list.".into());
    }
    state["active"] = json!(lease.is_some());
    state["index"] = json!(index.map(|i| i as i32).unwrap_or(-1));
    state["primary"] = json!(primary);
    state["action"] = json!(action);
    state["fit"] = json!(true);
    state["custom"] = json!(virtual_display_manager::vdd::available());
    if let Some(reason) = error {
        state["error"] = Value::String(reason);
    }
    let mut additions = virtual_display_manager::get_platform_additions();
    additions.insert("pd_screen".into(), state);
    Ok(PeerInfo {
        displays,
        platform_additions: serde_json::to_string(&additions)?,
        ..Default::default()
    })
}

impl Connection<'_> {
    pub(super) async fn handle_wireless_display(&mut self, request: String) {
        if request.len() > 256 || !self.is_authed_remote_conn() {
            return;
        }
        let Ok(command) = serde_json::from_str::<Request>(&request) else {
            return;
        };
        let action = match &command {
            Request::Open { .. } => "open",
            Request::Close => "close",
            Request::Status => "status",
            Request::Scale { .. } => "scale",
            Request::Configure { .. } => "configure",
        };
        let allowed = self.stream.is_secured()
            && self.peer_keyboard_enabled()
            && !self.view_camera
            && self.privacy_preparation.is_none()
            && virtual_display_manager::is_amyuni_idd()
            && virtual_display_manager::is_virtual_display_supported()
            && crate::platform::is_installed()
            && crate::platform::windows::is_self_service_running();
        let mut lease = self.wireless_display.take();
        let previous = lease.is_some();
        let owner = self.inner.id;
        let result = spawn_blocking(move || {
            let error = execute(&mut lease, command, allowed, owner)
                .err()
                .map(|err| err.to_string());
            let reply = snapshot(lease.as_ref(), action, error);
            (lease, reply)
        })
        .await;
        let reply = match result {
            Ok((lease, reply)) => {
                self.wireless_display = lease;
                reply
            }
            Err(err) => Err(err.into()),
        };
        // 无线副屏按会话临时订阅主机坐标，结束后恢复原先的光标选项。
        let active = self.wireless_display.is_some();
        if active != previous {
            if let Some(server) = self.server.upgrade() {
                server.write().unwrap().subscribe(
                    NAME_POS,
                    self.inner.clone(),
                    active || self.show_remote_cursor,
                );
            }
        }
        // 只向发起连接发送副屏状态，普通显示器列表依旧由显示服务同步。
        let mut msg = Message::new();
        match reply {
            Ok(info) => msg.set_peer_info(info),
            Err(err) => msg.set_message_box(base::message_proto::MessageBox {
                msgtype: "nook-nocancel-hasclose".into(),
                title: "Virtual display".into(),
                text: err.to_string(),
                ..Default::default()
            }),
        }
        self.send(msg).await;
        if active && allowed {
            if let Some((x, y)) = crate::get_cursor_pos() {
                let mut initial = Message::new();
                initial.set_cursor_position(CursorPosition {
                    x,
                    y,
                    ..Default::default()
                });
                self.send(initial).await;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wireless_requires_control_and_cannot_configure_an_unowned_screen() {
        let mut lease = None;
        assert!(execute(
            &mut lease,
            Request::Open {
                width: 0,
                height: 0,
                hz: 0
            },
            false,
            1
        )
        .is_err());
        assert!(execute(
            &mut lease,
            Request::Configure {
                width: 1920,
                height: 1080,
                hz: 60,
                dpi: 100,
            },
            true,
            1
        )
        .is_err());
        assert!(execute(&mut lease, Request::Scale { dpi: 150 }, true, 1).is_err());
        assert!(execute(&mut lease, Request::Close, false, 1).is_ok());
    }
}
