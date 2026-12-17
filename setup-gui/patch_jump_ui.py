# 一次性补丁：app.rs / ui/mod.rs / machines.rs 的跳板机 UI 接线
import io

def patch(path, pairs, must=True):
    s = io.open(path, encoding='utf-8').read()
    for a, b in pairs:
        n = s.count(a)
        tag = 'OK' if n == 1 else ('MULTI' if n > 1 else 'MISS')
        print(f"{path} | {a[:44].strip()[:44]!r} -> {n} [{tag}]")
        if n == 0 and must:
            raise SystemExit(f"pattern not found in {path}: {a[:60]!r}")
        s = s.replace(a, b)
    io.open(path, 'w', encoding='utf-8', newline='').write(s)

# ---------- app.rs ----------
patch('app.rs', [
    ('''    pub role: Role,
    pub template_id: String,
    pub group_idx: i32, // -1 = 无组
    pub remember_password: bool,
    pub notes: String,
}''',
     '''    pub role: Role,
    pub template_id: String,
    pub group_idx: i32, // -1 = 无组
    pub jump_via: String, // 空 = 直连；否则为跳板机 machine_id
    pub remember_password: bool,
    pub notes: String,
}'''),
    ('''            role: Role::Standalone,
            template_id: "basic".into(),
            group_idx: -1,
            remember_password: false,
            notes: String::new(),
        }
    }''',
     '''            role: Role::Standalone,
            template_id: "basic".into(),
            group_idx: -1,
            jump_via: String::new(),
            remember_password: false,
            notes: String::new(),
        }
    }'''),
    ('''                .unwrap_or(-1),
            remember_password: m.remember_password,''',
     '''                .unwrap_or(-1),
            jump_via: m.jump_via.clone().unwrap_or_default(),
            remember_password: m.remember_password,'''),
    ('''                m.role = e.role;
                m.group_id = group_id;
                m.remember_password = e.remember_password;
                m.notes = e.notes.clone();
            }
            if template_changed {''',
     '''                m.role = e.role;
                m.group_id = group_id;
                m.jump_via = if e.jump_via.is_empty() { None } else { Some(e.jump_via.clone()) };
                m.remember_password = e.remember_password;
                m.notes = e.notes.clone();
            }
            if template_changed {'''),
    ('''            m.role = e.role;
            m.group_id = group_id;
            m.remember_password = e.remember_password;
            m.notes = e.notes.clone();
            let reg = app.registry.clone();''',
     '''            m.role = e.role;
            m.group_id = group_id;
            m.jump_via = if e.jump_via.is_empty() { None } else { Some(e.jump_via.clone()) };
            m.remember_password = e.remember_password;
            m.notes = e.notes.clone();
            let reg = app.registry.clone();'''),
    ('''    pub(crate) fn mark_dirty(&mut self) {
        self.dirty = true;
    }''',
     '''    pub(crate) fn mark_dirty(&mut self) {
        self.dirty = true;
        // 同步跳板解析索引（轻量：机器数量级）
        self.pool.sync_machines(&self.state.machines);
    }'''),
    ('''        app.settings_draft = app.state.settings.clone();

        if demo {''',
     '''        app.settings_draft = app.state.settings.clone();
        app.pool.sync_machines(&app.state.machines);

        if demo {'''),
])

# ---------- ui/mod.rs ----------
patch('ui/mod.rs', [
    ('''                    ui.end_row();

                    ui.label("备注");''',
     '''                    ui.end_row();

                    ui.label("跳板机");
                    ui.vertical(|ui| {
                        ui.horizontal(|ui| {
                            ui.radio_value(&mut e.jump_via, String::new(), "直连");
                            let machines = app.state.machines.clone();
                            let others: Vec<_> = machines
                                .iter()
                                .filter(|m| Some(&m.id) != e.id.as_ref())
                                .map(|m| (m.id.clone(), m.name.clone(), m.host.clone()))
                                .collect();
                            let sel_label = others
                                .iter()
                                .find(|(id, _, _)| *id == e.jump_via)
                                .map(|(_, n, _)| n.clone())
                                .unwrap_or_else(|| "选择…".into());
                            egui::ComboBox::from_id_salt("jump_via_combo")
                                .selected_text(sel_label)
                                .show_ui(ui, |ui| {
                                    for (id, name, host) in &others {
                                        ui.selectable_value(
                                            &mut e.jump_via,
                                            id.clone(),
                                            format!("{name} ({host})"),
                                        );
                                    }
                                });
                        });
                        ui.label(
                            egui::RichText::new(
                                "NAT 段 VM 等不可直达的机器经此机器跳转（等价 ssh -J）；仅支持一级跳板",
                            )
                            .weak()
                            .small(),
                        );
                    });
                    ui.end_row();

                    ui.label("备注");'''),
])

# ---------- machines.rs ----------
patch('ui/machines.rs', [
    ('''        if ui
            .selectable_label(selected, name_rich)
            .on_hover_text(format!(
                "{}@{}:{}  {}\\n{}",
                m.username,
                m.host,
                m.port,
                m.distro
                    .as_ref()
                    .map(|d| d.pretty.clone())
                    .unwrap_or_else(|| "未探测".into()),
                m.notes.lines().last().unwrap_or("")
            ))
            .clicked()
        {''',
     '''        let jump_txt = m
            .jump_via
            .as_ref()
            .and_then(|jid| {
                app.state
                    .machines
                    .iter()
                    .find(|x| &x.id == jid)
                    .map(|x| format!("\\n⤴ 经跳板机「{}」", x.name))
            })
            .unwrap_or_default();
        if ui
            .selectable_label(selected, name_rich)
            .on_hover_text(format!(
                "{}@{}:{}  {}{}\\n{}",
                m.username,
                m.host,
                m.port,
                m.distro
                    .as_ref()
                    .map(|d| d.pretty.clone())
                    .unwrap_or_else(|| "未探测".into()),
                jump_txt,
                m.notes.lines().last().unwrap_or("")
            ))
            .clicked()
        {'''),
])

print("ALL PATCHES DONE")
