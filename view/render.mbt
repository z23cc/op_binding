// The default NativeBit renderer for a bound form, and the per-field escape
// hatch.
//
// Two entries into the same behaviour: a host may replace one field's control
// through `FieldBindingConfig::with_custom_widget` and keep this layer's
// validation, focus, accessibility and four-state handling, or it may ignore
// this file entirely, drive `BindingSession` and `transport` directly, and draw
// everything itself. Neither path reimplements the state machine.

///|
/// Everything a `custom_widget` needs in order to behave exactly like the
/// default control it replaces.
///
/// Apply `.key(ctx.input_key)` and `.ax_invalid(ctx.invalid)` to the control
/// node: the key is what keeps focus and the IME composition pinned across a
/// refresh, and `ax_invalid` is what binds the error node this layer renders
/// beside the widget through `ax_error_for(ctx.input_key)`.
pub struct NativeFieldCtx[Msg] {
  pointer : String
  label : String
  /// Stable, non-zero, unique within the view.
  input_key : UInt64
  /// Key of the `ErrorMessage` node naming `input_key`.
  error_key : UInt64
  required : Bool
  write_only : Bool
  /// The server rejected this value: publish `ax_invalid(true)`.
  invalid : Bool
  /// The rejection text, empty when there is none.
  error : String
  /// The current draft value, verbatim -- half-typed numbers included.
  value : @headless.FieldDraft
  /// The locked schema node at this pointer.
  schema : @json.Json?
  /// An IME composition is open on this control.
  composing : Bool
  theme : @base.Theme
  priv lift : (FieldEvent) -> Msg
}

///|
/// Raise a widget event into the host's message type.
pub fn[Msg] NativeFieldCtx::emit(
  self : NativeFieldCtx[Msg],
  event : FieldEvent,
) -> Msg {
  (self.lift)(event)
}

///|
/// Raise a draft event straight into the state machine, for a widget whose
/// shape has no `FieldEvent` -- an array editor, a date picker, a map.
pub fn[Msg] NativeFieldCtx::emit_draft(
  self : NativeFieldCtx[Msg],
  event : @headless.DraftEvent,
) -> Msg {
  (self.lift)(Draft(event~))
}

///|
/// The `ErrorMessage` node for this field, owned by `input_key`. `None` when the
/// field carries no error, which is also when NBAX v5 drops the relation.
pub fn[Msg] NativeFieldCtx::error_node(
  self : NativeFieldCtx[Msg],
) -> @element.Element[Msg]? {
  guard self.error != "" else { return None }
  Some(
    @element.text(
      self.error,
      size_pt=self.theme.label_size_pt,
      color=self.theme.text_error,
      wrap=false,
    )
    .key(self.error_key)
    .flex_shrink(0.0)
    .overflow(Clip)
    .ax_error_for(self.input_key),
  )
}

///|
/// One rendered form: its root element, and the overlays the host must merge
/// into its own `layer_stack`. Select lists live in overlays, so a bound form
/// cannot own the top layer by itself.
pub struct FormRender[Msg] {
  root : @element.Element[Msg]
  overlays : Array[@element.OverlayEntry[Msg]]
}

///|
/// Render one bound form.
///
/// `errors` drives `ax_invalid` and the `ax_error_for` nodes; `blocks` are the
/// view's own refusals and are shown in the form-level summary, since by
/// construction they name fields with no control to attach to.
pub fn[Msg] render_form(
  state~ : FormViewState,
  draft~ : @headless.DraftState,
  config~ : FieldBindingConfig[Msg],
  plans~ : Array[FieldPlan],
  errors~ : FieldErrors,
  theme~ : @base.Theme,
  lift~ : (FieldEvent) -> Msg,
  width_pt~ : Float = 320.0,
) -> FormRender[Msg] {
  let contract = draft.contract()
  let form_instance_id = draft.form_instance_id
  let children : Array[@element.Element[Msg]] = []
  let overlays : Array[@element.OverlayEntry[Msg]] = []
  let focus = state.focus_request()
  for plan in plans {
    guard plan.rendered else { continue }
    let pointer = plan.pointer
    let input_key = field_key(form_instance_id~, pointer~)
    let error = match errors.for_pointer(pointer) {
      Some(text) => text
      None => ""
    }
    let ctx : NativeFieldCtx[Msg] = {
      pointer,
      label: plan.label,
      input_key,
      error_key: error_key(form_instance_id~, pointer~),
      required: plan.required,
      write_only: plan.write_only,
      invalid: error != "",
      error,
      value: match draft.field(pointer) {
        Some(value) => value
        None => Absent
      },
      schema: contract.schema_at(pointer),
      // A `custom_widget` keeps its own editor, so its composition is visible
      // only to the state machine. Reading both sources is what lets a slot see
      // that it is mid-composition at all.
      composing: state.is_composing(pointer) ||
      draft.composing_pointers().contains(pointer),
      theme,
      lift,
    }
    let mut group = match config.custom_widget(pointer) {
      Some(render) =>
        @element.div()
        .col()
        .w_pt(width_pt)
        .gap(4.0)
        .child(render(ctx))
        .child_opt(ctx.error_node())
      None =>
        match plan.kind {
          Text | Integer | Decimal =>
            // `base`'s own text input already publishes `ax_invalid(true)` and
            // an `ax_error_for(input_key)` node when `error` is non-empty, and
            // passes the marked range through untouched.
            @base.text_input_view(
              state
              .text_model(pointer)
              .unwrap_or(
                @base.TextInputModel::new(text=draft_text(draft, pointer)),
              ),
              event => lift(Text(pointer~, event~)),
              theme,
              input_key,
              label=plan.label,
              error~,
              width_pt~,
            )
          Toggle => {
            let value = draft_bool(draft, pointer)
            @element.div()
            .col()
            .w_pt(width_pt)
            .gap(4.0)
            .child(
              @base.checkbox(
                plan.label,
                value,
                lift(Toggle(pointer~, value=!value)),
                theme,
                input_key,
              ).ax_invalid(ctx.invalid),
            )
            .child_opt(ctx.error_node())
          }
          Choice(values) => {
            let options : Array[@base.SelectOption] = []
            for value in values {
              options.push(
                @base.SelectOption::new(
                  option_key(form_instance_id~, pointer~, value~),
                  value,
                ),
              )
            }
            let current = draft_text(draft, pointer)
            let selected = if values.contains(current) {
              option_key(form_instance_id~, pointer~, value=current)
            } else {
              0UL
            }
            let (trigger, overlay) = @base.select_view(
              state.select_model(pointer),
              action => lift(Choose(pointer~, action~)),
              plan.label,
              options,
              selected,
              theme,
              input_key,
              width_pt~,
            )
            match overlay {
              Some(entry) => overlays.push(entry)
              None => ()
            }
            @element.div()
            .col()
            .w_pt(width_pt)
            .gap(4.0)
            .child(trigger.ax_invalid(ctx.invalid))
            .child_opt(ctx.error_node())
          }
          // `rendered` is false for these, so the guard above already skipped
          // them; drawing nothing keeps the match total without inventing a
          // control for a field that has none.
          Unsupported => @element.div().ax_hidden()
        }
    }
    if focus == Some(pointer) {
      // `scope_autofocus` fires on the off-to-on transition, so this moves focus
      // on exactly the frame the request was raised and never again.
      group = group.focus_scope(autofocus=true)
    }
    children.push(group)
  }
  let summary = errors.summary_lines()
  if summary.length() > 0 {
    let lines : Array[@element.Element[Msg]] = []
    for line in summary {
      lines.push(
        @element.text(
          line,
          size_pt=theme.label_size_pt,
          color=theme.text_error,
          wrap=true,
        ),
      )
    }
    children.push(
      @element.div()
      .col()
      .w_pt(width_pt)
      .gap(2.0)
      .children(lines)
      // A form-level refusal that names no control is announced as a status, or
      // a screen reader would never reach it: it owns no input.
      .ax(role=Status, label=summary.join(" ")),
    )
  }
  {
    root: @element.div().col().w_pt(width_pt).gap(10.0).children(children),
    overlays,
  }
}
