// The view's own per-control state, and the translation from widget events into
// draft events.
//
// The text controls' `TextEditState` -- caret, selection and IME marked range --
// lives here and is the source of truth for what is on screen. A control is
// rebuilt from draft text only when the draft text actually moved under it and
// no composition is open: rebuilding from a string throws the caret and the
// marked range away, which is exactly how characters get lost mid-composition.

///|
/// One widget event, in the vocabulary of this layer. `Draft` is the escape
/// hatch a `custom_widget` uses to speak to the state machine directly while
/// still routing through the same translation and the same focus handling.
pub(all) enum FieldEvent {
  Text(pointer~ : String, event~ : @base.TextInputEvent)
  Toggle(pointer~ : String, value~ : Bool)
  Choose(pointer~ : String, action~ : @base.SelectEvent)
  Draft(event~ : @headless.DraftEvent)
}

///|
/// The control state of one open form instance.
pub struct FormViewState {
  form_instance_id : UInt64
  priv texts : Map[String, @base.TextInputModel]
  priv selects : Map[String, @base.SelectModel]
  /// Committed text captured when a composition opened, so an abandoned
  /// composition restores exactly what was there before it started.
  priv composing_base : Map[String, String]
  /// Enum values per pointer, so a picked option key resolves back to a value
  /// without the renderer having to hand the option list to the updater.
  priv choices : Map[String, Array[String]]
  priv focus_request : String?
}

///|
/// Open control state for one form, seeded from its draft.
pub fn FormViewState::new(
  form_instance_id~ : UInt64,
  draft~ : @headless.DraftState,
  plans~ : Array[FieldPlan],
) -> FormViewState {
  let state = {
    form_instance_id,
    texts: Map([]),
    selects: Map([]),
    composing_base: Map([]),
    choices: Map([]),
    focus_request: None,
  }
  for plan in plans {
    // A `writeOnly` field never uses a default plaintext control (it is either
    // unrendered or owned by a custom widget), so never mirror its value into
    // `FormViewState` widget buffers.
    if plan.write_only {
      continue
    }
    match plan.kind {
      Choice(values) => {
        let out : Array[String] = []
        for value in values {
          out.push(value)
        }
        state.choices[plan.pointer] = out
        state.selects[plan.pointer] = @base.SelectModel::closed()
      }
      Text | Integer | Decimal =>
        state.texts[plan.pointer] = @base.TextInputModel::new(
          text=draft_text(draft, plan.pointer),
        )
      Toggle | Unsupported => ()
    }
  }
  state
}

///|
pub fn FormViewState::text_model(
  self : FormViewState,
  pointer : String,
) -> @base.TextInputModel? {
  self.texts.get(pointer)
}

///|
pub fn FormViewState::select_model(
  self : FormViewState,
  pointer : String,
) -> @base.SelectModel {
  match self.selects.get(pointer) {
    Some(model) => model
    None => @base.SelectModel::closed()
  }
}

///|
pub fn FormViewState::choice_values(
  self : FormViewState,
  pointer : String,
) -> Array[String] {
  match self.choices.get(pointer) {
    Some(values) => {
      let out : Array[String] = []
      for value in values {
        out.push(value)
      }
      out
    }
    None => []
  }
}

///|
/// True while this control holds an open IME composition.
pub fn FormViewState::is_composing(
  self : FormViewState,
  pointer : String,
) -> Bool {
  match self.texts.get(pointer) {
    Some(model) => model.edit.has_marked()
    None => false
  }
}

///|
/// True while *any* control in this form holds an open IME composition.
pub fn FormViewState::any_composing(self : FormViewState) -> Bool {
  for _, model in self.texts {
    if model.edit.has_marked() {
      return true
    }
  }
  false
}

///|
/// The control the view should focus on its next frame, if any.
pub fn FormViewState::focus_request(self : FormViewState) -> String? {
  self.focus_request
}

///|
/// Clear the pending focus request. The host calls this once the frame carrying
/// it has been submitted; `autofocus` fires on the off-to-on transition, so a
/// request left standing would never fire a second time.
pub fn FormViewState::clear_focus_request(
  self : FormViewState,
) -> FormViewState {
  { ..self.copy(), focus_request: None, }
}

///|
/// Move focus onto a refused field.
///
/// The caller is responsible for the address: a focus request names a form and
/// a pointer, and only the form it names may act on it. The driver's
/// `FocusRequested` carries both, so a host forwards one here only when its
/// `form_instance_id` is this state's.
///
/// Refused here: a pointer this form does not draw, and any composition open
/// anywhere in the form. Moving focus tears down the candidate window of
/// *whatever control holds it*, not only of the control being focused, so the
/// guard is per form and not per field. `draft` is accepted so a composition the
/// state machine knows about -- one inside a `custom_widget`, which keeps its
/// own editor and never appears in `texts` -- counts too.
///
/// A request already standing wins, since the first refused field is the one to
/// correct.
pub fn FormViewState::request_focus(
  self : FormViewState,
  pointer : String,
  plans~ : Array[FieldPlan],
  draft? : @headless.DraftState,
) -> FormViewState {
  guard self.focus_request is None else { return self.copy() }
  guard !self.any_composing() else { return self.copy() }
  if draft is Some(state) && state.composing_pointers().length() > 0 {
    return self.copy()
  }
  for plan in plans {
    if plan.pointer == pointer && plan.rendered {
      return { ..self.copy(), focus_request: Some(pointer), }
    }
  }
  self.copy()
}

///|
/// Adopt draft text the state machine let through. A control holding an open
/// composition is left exactly as it is, and so is one whose text already
/// agrees with the draft -- the common case, since every local edit is pushed
/// into the draft synchronously.
pub fn FormViewState::sync_from_draft(
  self : FormViewState,
  draft~ : @headless.DraftState,
) -> FormViewState {
  let next = self.copy()
  for pointer, model in self.texts {
    if model.edit.has_marked() {
      continue
    }
    let remote = draft_text(draft, pointer)
    if model.edit.committed_text() != remote {
      next.texts[pointer] = @base.TextInputModel::new(text=remote)
    }
  }
  next
}

///|
/// Apply one widget event, yielding the draft events the session owes.
///
/// The IME transitions are derived here, from the marked range alone:
///   * unmarked -> marked: `CompositionStart`, then `CompositionUpdate`;
///   * marked -> marked: `CompositionUpdate`;
///   * marked -> unmarked: `CompositionCommit`, or `CompositionCancel` when the
///     committed text came back to what it was before the composition opened;
///   * unmarked -> unmarked: `EditField`, and only when the committed text
///     actually changed.
///
/// That last clause is load-bearing. A text control reports caret moves,
/// selection changes and focus with the same `Edit` event as a keystroke, and
/// `EditField` marks the draft dirty and advances `edit_gen` -- so without it,
/// clicking into a clean field would lock that draft against every background
/// refresh and void a conflict confirmation the user was still holding.
pub fn FormViewState::apply(
  self : FormViewState,
  event : FieldEvent,
  draft~ : @headless.DraftState,
) -> (FormViewState, Array[@headless.DraftEvent]) {
  match event {
    Draft(event~) => (self, [event])
    Toggle(pointer~, value~) => (self, [EditField(pointer~, value=Bool(value))])
    Text(pointer~, event~) => {
      guard self.texts.get(pointer) is Some(before) else { return (self, []) }
      let (after, _) = @base.text_input_update(before, event)
      let next = self.copy()
      next.texts[pointer] = after
      let was = before.edit.has_marked()
      let now = after.edit.has_marked()
      let text = after.edit.committed_text()
      if now {
        if !was {
          next.composing_base[pointer] = before.edit.committed_text()
          return (
            next,
            [
              CompositionStart(pointer~),
              CompositionUpdate(pointer~, value=RawText(text)),
            ],
          )
        }
        return (next, [CompositionUpdate(pointer~, value=RawText(text))])
      }
      if was {
        let base = match self.composing_base.get(pointer) {
          Some(previous) => previous
          None => ""
        }
        next.composing_base.remove(pointer)
        return (
          next,
          [
            if text == base {
              CompositionCancel(pointer~, value=RawText(text))
            } else {
              CompositionCommit(pointer~, value=RawText(text))
            },
          ],
        )
      }
      if text == before.edit.committed_text() {
        // A caret move, a selection, a focus change: the control's state moved,
        // the value did not.
        return (next, [])
      }
      (next, [EditField(pointer~, value=RawText(text))])
    }
    Choose(pointer~, action~) => {
      let model = self.select_model(pointer)
      let values = self.choice_values(pointer)
      let options : Array[@base.SelectOption] = []
      for value in values {
        options.push(
          @base.SelectOption::new(
            option_key(form_instance_id=self.form_instance_id, pointer~, value~),
            value,
          ),
        )
      }
      // The fourth argument is the *selected option's* key, not the list's:
      // it is what decides which row opens highlighted. Handing it the list key
      // matches no option, so every open would start on nothing.
      let current = draft_text(draft, pointer)
      let selected = if values.contains(current) {
        option_key(
          form_instance_id=self.form_instance_id,
          pointer~,
          value=current,
        )
      } else {
        0UL
      }
      let (after, outcome) = @base.select_update(
        model, action, options, selected,
      )
      let next = self.copy()
      next.selects[pointer] = after
      match outcome {
        Picked(key) => {
          for value in values {
            if option_key(
                form_instance_id=self.form_instance_id,
                pointer~,
                value~,
              ) ==
              key {
              // Re-picking the value already in the draft closes the list and
              // nothing more: it is not an edit, and must not dirty the draft.
              if draft_text(draft, pointer) == value {
                return (next, [])
              }
              return (next, [EditField(pointer~, value=RawText(value))])
            }
          }
          (next, [])
        }
        Idle | Closed => (next, [])
      }
    }
  }
}

///|
/// A fresh state sharing nothing mutable with `self`: every transition above
/// returns a new value, so a caller holding the previous one still sees it.
fn FormViewState::copy(self : FormViewState) -> FormViewState {
  let texts : Map[String, @base.TextInputModel] = Map([])
  for k, v in self.texts {
    texts[k] = v
  }
  let selects : Map[String, @base.SelectModel] = Map([])
  for k, v in self.selects {
    selects[k] = v
  }
  let composing_base : Map[String, String] = Map([])
  for k, v in self.composing_base {
    composing_base[k] = v
  }
  let choices : Map[String, Array[String]] = Map([])
  for k, v in self.choices {
    let out : Array[String] = []
    for value in v {
      out.push(value)
    }
    choices[k] = out
  }
  {
    form_instance_id: self.form_instance_id,
    texts,
    selects,
    composing_base,
    choices,
    focus_request: self.focus_request,
  }
}

///|
/// A draft field as control text. `Absent` and a missing key are both an empty
/// box; `ExplicitNull` is not, so clearing a nullable field stays distinct from
/// never having touched it.
pub fn draft_text(draft : @headless.DraftState, pointer : String) -> String {
  match draft.field(pointer) {
    Some(RawText(text)) => text
    Some(Bool(true)) => "true"
    Some(Bool(false)) => "false"
    _ => ""
  }
}

///|
/// A draft field as a checkbox value.
pub fn draft_bool(draft : @headless.DraftState, pointer : String) -> Bool {
  match draft.field(pointer) {
    Some(Bool(value)) => value
    Some(RawText("true")) => true
    _ => false
  }
}
