//! 通用“输入过滤 + 下拉候选”组件。
//!
//! egui 0.38 没有原生 autocomplete，这里用 `ComboBox` 的弹层放一个 `TextEdit`，
//! 按输入实时过滤候选项；过滤字符串必须由调用方持有（放进 App 状态），
//! 否则 egui 每帧重绘会把输入清掉。
//! 候选项保留手输值的能力：输入无匹配时提供“使用输入值”一项。

/// `options` 为 (值, 显示标签)；点选后写回 `value`，并清空 `filter`。
#[allow(clippy::too_many_arguments)]
pub(crate) fn searchable_combo(
    ui: &mut egui::Ui,
    id_salt: impl egui::AsIdSalt,
    options: &[(String, String)],
    value: &mut String,
    filter: &mut String,
    hint: &str,
    width: f32,
) -> egui::Response {
    let shown = options
        .iter()
        .find(|(v, _)| v == value)
        .map(|(_, label)| label.clone())
        .unwrap_or_else(|| {
            if value.is_empty() {
                "选择…".into()
            } else {
                value.clone()
            }
        });

    let button_text = if filter.trim().is_empty() {
        shown
    } else {
        format!("{shown}（过滤:{}）", filter.trim())
    };
    egui::ComboBox::from_id_salt(id_salt)
        .selected_text(button_text)
        .width(width)
        // 默认的 CloseOnClick 会把弹层里输入框的点击也当成“关闭”；
        // 改成只在点弹层外关闭，才能在搜索框里正常输入。
        .close_behavior(egui::PopupCloseBehavior::CloseOnClickOutside)
        .show_ui(ui, |ui| {
            ui.set_min_width(width);
            ui.horizontal(|ui| {
                ui.add(
                    egui::TextEdit::singleline(filter)
                        .hint_text(hint)
                        .desired_width((width - 26.0).max(60.0)),
                );
                if ui.small_button("×").clicked() {
                    filter.clear();
                }
            });
            ui.separator();

            let needle = filter.trim().to_lowercase();
            let mut shown_any = false;
            egui::ScrollArea::vertical()
                .max_height(260.0)
                .show(ui, |ui| {
                    for (v, label) in options {
                        if !needle.is_empty()
                            && !label.to_lowercase().contains(&needle)
                            && !v.to_lowercase().contains(&needle)
                        {
                            continue;
                        }
                        shown_any = true;
                        if ui.selectable_value(value, v.clone(), label).clicked() {
                            filter.clear();
                            egui::Popup::close_all(ui.ctx());
                        }
                    }
                    // 允许任意手输值（脚本对不认识的 os-variant 会回落 generic）
                    if !needle.is_empty()
                        && !options.iter().any(|(v, _)| v.eq_ignore_ascii_case(&needle))
                    {
                        let typed = filter.trim().to_string();
                        if ui
                            .selectable_value(value, typed.clone(), format!("使用输入值：{typed}"))
                            .clicked()
                        {
                            filter.clear();
                            egui::Popup::close_all(ui.ctx());
                        }
                    }
                    if !shown_any && needle.is_empty() {
                        ui.label("（无候选项）");
                    }
                });
        })
        .response
}
