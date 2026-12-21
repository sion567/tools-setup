//! 通用“输入过滤 + 下拉候选”组件。
//!
//! egui 0.38 没有原生 autocomplete，这里用自己的按钮 + `Popup` 弹层放一个
//! `TextEdit`，按输入实时过滤候选项；过滤状态必须由调用方持有（放进 App 状态），
//! 否则 egui 每帧重绘会把输入清掉。
//! 弹层开合用自家 id 跟踪（不依赖 ComboBox 内部的 id 派生规则）：
//! * 关闭时立即清空过滤词——搜索是临时动作，残留的旧过滤词会在下次打开时
//!   悄悄把候选筛得只剩几条，看起来就像“候选缺失/少了某些系统”；
//! * 打开瞬间把焦点交给过滤输入框，省掉“点开 → 再点输入框”那一步。
//!
//! 候选项保留手输值的能力：输入无匹配时提供“使用输入值”一项。

/// 可搜索下拉的跨帧状态（调用方放进 App 持有）。
#[derive(Default)]
pub(crate) struct SearchFilter {
    /// 弹层里的过滤输入
    pub text: String,
    /// 上一帧弹层是否开着：用于检测“这一帧刚打开”（聚焦输入框）
    was_open: bool,
}

/// `options` 为 (值, 显示标签)；点选后写回 `value`，并清空过滤词。
#[allow(clippy::too_many_arguments)]
pub(crate) fn searchable_combo(
    ui: &mut egui::Ui,
    id_salt: impl egui::AsIdSalt,
    options: &[(String, String)],
    value: &mut String,
    filter: &mut SearchFilter,
    hint: &str,
    width: f32,
) -> egui::Response {
    // 弹层 id 由本组件自派生、自跟踪（scope_id + 自定 salt，同一位置逐帧稳定），
    // 不与任何 egui 内部 id 派生规则耦合
    let popup_id = ui.scope_id().with_salt(egui::IdSalt::new(&id_salt));
    let is_open = egui::Popup::is_id_open(ui.ctx(), popup_id);
    let just_opened = is_open && !filter.was_open;
    filter.was_open = is_open;
    if !is_open {
        // 关着就不该留过滤词：残留下来会在下次打开时悄悄筛掉候选，
        // 按钮上也会一直挂着“（过滤:…）”
        filter.text.clear();
    }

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
    let mut button_text = shown;
    if !filter.text.trim().is_empty() {
        button_text.push_str(&format!("（过滤:{}）", filter.text.trim()));
    }
    button_text.push_str(" ▾");

    let button = ui.add(
        egui::Button::new(button_text)
            .min_size(egui::vec2(width, 0.0))
            .wrap(),
    );

    egui::Popup::menu(&button)
        .id(popup_id)
        .width(width)
        // 默认的 CloseOnClick 会把弹层里输入框的点击也当成“关闭”；
        // 改成只在点弹层外关闭，才能在搜索框里正常输入。
        .close_behavior(egui::PopupCloseBehavior::CloseOnClickOutside)
        .show(|ui| {
            ui.set_min_width(width);
            ui.horizontal(|ui| {
                let edit = ui.add(
                    egui::TextEdit::singleline(&mut filter.text)
                        .hint_text(hint)
                        .desired_width((width - 26.0).max(60.0)),
                );
                if just_opened {
                    edit.request_focus();
                }
                if ui.small_button("×").clicked() {
                    filter.text.clear();
                }
            });
            ui.separator();

            // 当前值不在候选里（陈旧默认值/手输值）时只提示一句，不往候选列表里
            // 插“xxx（当前值）”——那会让旧默认值永远占着第一行当默认项，
            // 挤压真实候选还喧宾夺主；按钮上本来就显示着当前值，点任一候选即覆盖
            if !value.trim().is_empty() && !options.iter().any(|(v, _)| v == value) {
                ui.label(
                    egui::RichText::new(format!(
                        "当前值：{}（不在候选中，点选候选即覆盖）",
                        value.trim()
                    ))
                    .weak()
                    .small(),
                );
            }

            let needle = filter.text.trim().to_lowercase();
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
                            filter.text.clear();
                            egui::Popup::close_all(ui.ctx());
                        }
                    }
                    // 允许任意手输值（脚本对不认识的 os-variant 会回落 generic）
                    if !needle.is_empty()
                        && !options.iter().any(|(v, _)| v.eq_ignore_ascii_case(&needle))
                    {
                        let typed = filter.text.trim().to_string();
                        if ui
                            .selectable_value(value, typed.clone(), format!("使用输入值：{typed}"))
                            .clicked()
                        {
                            filter.text.clear();
                            egui::Popup::close_all(ui.ctx());
                        }
                    }
                    if !shown_any && needle.is_empty() {
                        ui.label("（无候选项）");
                    }
                });
        });

    button
}
