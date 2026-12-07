//! Vim keybinding dialect frontend state machine.
//!
//! Compiles Vim verb-then-object sequences (operators `d`/`c`/`y`/`>`/`<`/`g~`/`gu`/`gU`,
//! `[count1]["reg][op][count2][motion|textobj]`, Visual `v`/`V`, Insert sessions, and `.`
//! dot repeat) into the shared [`Command`] algebra without touching buffer state.

use super::Dialect;
use crate::command::{
    Actor, CaseMode, Command, Direction, EditCommand, HistoryCommand, Mode, MoveBehavior,
    NavCommand, SelectionTransform, SyntaxNodeKind, TextObject, TextObjectScope, VimMotionOp,
    VimWordTarget, WordKind,
};
use crate::input::{KeyCode, KeyEvent, Modifiers};
use smallvec::{SmallVec, smallvec};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum VimOperator {
    Delete,
    Change,
    Yank,
    Indent,
    Outdent,
    Case(CaseMode),
}

impl VimOperator {
    fn motion_op(self) -> Option<VimMotionOp> {
        match self {
            Self::Delete => Some(VimMotionOp::Delete),
            Self::Change => Some(VimMotionOp::Change),
            Self::Yank => Some(VimMotionOp::Yank),
            _ => None,
        }
    }

    fn doubles_with(self, ch: char) -> bool {
        matches!(
            (self, ch),
            (Self::Delete, 'd')
                | (Self::Change, 'c')
                | (Self::Yank, 'y')
                | (Self::Indent, '>')
                | (Self::Outdent, '<')
                | (Self::Case(CaseMode::Toggle), '~')
                | (Self::Case(CaseMode::Lower), 'u')
                | (Self::Case(CaseMode::Upper), 'U')
        )
    }

    fn to_edit(self, register: char, linewise: bool) -> EditCommand {
        match self {
            Self::Delete if linewise => EditCommand::DeleteSelectionLinewise {
                register: Some(register),
            },
            Self::Change if linewise => EditCommand::ChangeSelectionLinewise {
                register: Some(register),
            },
            Self::Delete | Self::Change => EditCommand::DeleteSelection {
                register: Some(register),
            },
            Self::Yank => {
                if linewise {
                    EditCommand::YankLinewise { register }
                } else {
                    EditCommand::Yank { register }
                }
            }
            Self::Indent => EditCommand::Indent { count: 1 },
            Self::Outdent => EditCommand::Outdent { count: 1 },
            Self::Case(mode) => EditCommand::SwitchCase { mode },
        }
    }
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
enum PendingState {
    #[default]
    None,
    Register,
    Operator(VimOperator),
    OperatorG(VimOperator),
    OperatorFindChar {
        op: VimOperator,
        dir: Direction,
        inclusive: bool,
    },
    OperatorTextObject {
        op: VimOperator,
        scope: TextObjectScope,
    },
    GPrefix,
    /// `gr` (Neovim's LSP prefix): `grr`, `gri`, `grt`.
    GrPrefix,
    Bracket(Direction),
    FindChar {
        dir: Direction,
        inclusive: bool,
    },
    ReplaceChar,
    VisualTextObject(TextObjectScope),
    VisualGPrefix,
    VisualFindChar {
        dir: Direction,
        inclusive: bool,
    },
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
struct LastFindChar {
    ch: char,
    dir: Direction,
    inclusive: bool,
}

/// The keys of a completed change, replayed by `.`.
#[derive(Clone, Debug)]
struct RecordedChange {
    /// Keys without their count digits, so `.` can substitute its own count.
    keys: Vec<KeyEvent>,
    count: Option<u32>,
}

/// Stateful Vim keystroke compiler strictly separated from buffer state.
#[derive(Debug, Default)]
pub struct VimDialect {
    mode: Mode,
    visual_line: bool,
    count: Option<u32>,
    op_count: Option<u32>,
    register: Option<char>,
    pending: PendingState,
    last_find: Option<LastFindChar>,
    /// Keys (minus count digits) of the command being typed, and the count it consumed.
    change_keys: Vec<KeyEvent>,
    change_count: Option<u32>,
    /// Set when the keys typed so far completed a change that `.` should repeat.
    change_done: bool,
    /// Set by a cursor key in Insert mode: the session is then not recorded, and `.` keeps
    /// repeating the change before it.
    // ponytail: Vim repeats the text typed after the last cursor move; record from there if
    // users rely on it.
    insert_change_broken: bool,
    last_change: Option<RecordedChange>,
}

impl VimDialect {
    pub fn new() -> Self {
        Self::default()
    }

    fn take_count(&mut self) -> u32 {
        self.take_explicit_count().unwrap_or(1)
    }

    fn take_explicit_count(&mut self) -> Option<u32> {
        let c1 = self.count.take();
        let c2 = self.op_count.take();
        let count = match (c1, c2) {
            (None, None) => None,
            (Some(a), None) | (None, Some(a)) => Some(a.max(1)),
            (Some(a), Some(b)) => Some(a.saturating_mul(b).max(1)),
        };
        if count.is_some() {
            self.change_count = count;
        }
        count
    }

    fn take_register(&mut self) -> char {
        self.register.take().unwrap_or('"')
    }

    fn navigate(&mut self, cmds: &mut SmallVec<[Command; 4]>, nav: NavCommand) {
        self.clear_prefixes();
        cmds.push(Command::Navigate(nav));
    }

    fn clear_prefixes(&mut self) {
        self.count = None;
        self.op_count = None;
        self.register = None;
        self.pending = PendingState::None;
    }

    fn begin_insert_session(
        &mut self,
        cmds: impl IntoIterator<Item = Command>,
    ) -> SmallVec<[Command; 4]> {
        self.mode = Mode::Insert;
        self.visual_line = false;
        self.insert_change_broken = false;
        cmds.into_iter().collect()
    }

    /// Marks the keys typed so far as a complete change for `.` to repeat.
    fn record_normal_change(&mut self) {
        self.change_done = true;
    }

    /// `[count].`: replays the last change's keys, with `count` replacing its original count.
    fn repeat_last_change(&mut self) -> SmallVec<[Command; 4]> {
        let count = self.take_explicit_count();
        self.register = None;
        let Some(change) = self.last_change.clone() else {
            return SmallVec::new();
        };
        self.count = count.or(change.count);
        self.change_keys.clear();
        self.change_count = None;
        let mut cmds = SmallVec::new();
        for key in change.keys {
            // Goes through `on_key`, so the replay is recorded again with the new count.
            cmds.extend(self.on_key(key));
        }
        cmds
    }

    fn dispatch_key(&mut self, key: KeyEvent) -> SmallVec<[Command; 4]> {
        if self.mode == Mode::Insert {
            return self.on_key_insert(key);
        }
        if self.mode == Mode::Select {
            return self.on_key_visual(key);
        }
        if self.pending != PendingState::None {
            let pending = std::mem::replace(&mut self.pending, PendingState::None);
            return self.on_key_pending(pending, key);
        }
        self.on_key_normal(key)
    }

    fn on_key_insert(&mut self, key: KeyEvent) -> SmallVec<[Command; 4]> {
        let mut cmds = SmallVec::new();
        match (key.code, key.modifiers) {
            (KeyCode::Escape, _) => {
                self.mode = Mode::Normal;
                self.clear_prefixes();
                if !std::mem::take(&mut self.insert_change_broken) {
                    self.record_normal_change();
                }
                cmds.extend([
                    Command::SetMode(Mode::Normal),
                    Command::Select(SelectionTransform::MoveGraphemeOnLine {
                        dir: Direction::Backward,
                        count: 1,
                        behavior: MoveBehavior::Move,
                        clamp_before_eol: true,
                    }),
                    Command::History(HistoryCommand::CommitTransaction),
                ]);
            }
            (KeyCode::Enter, _) => {
                cmds.push(Command::Edit(EditCommand::InsertNewline));
            }
            (KeyCode::Backspace, _) => {
                cmds.push(Command::Edit(EditCommand::DeleteBackward { count: 1 }));
            }
            (KeyCode::Delete, _) => {
                cmds.push(Command::Edit(EditCommand::DeleteForward { count: 1 }));
            }
            (KeyCode::Tab, _) => {
                cmds.push(Command::Edit(EditCommand::InsertTab));
            }
            (KeyCode::Left, _) => {
                self.insert_change_broken = true;
                cmds.push(Command::Select(SelectionTransform::MoveGraphemeOnLine {
                    dir: Direction::Backward,
                    count: 1,
                    behavior: MoveBehavior::Move,
                    clamp_before_eol: false,
                }));
            }
            (KeyCode::Right, _) => {
                self.insert_change_broken = true;
                cmds.push(Command::Select(SelectionTransform::MoveGraphemeOnLine {
                    dir: Direction::Forward,
                    count: 1,
                    behavior: MoveBehavior::Move,
                    clamp_before_eol: false,
                }));
            }
            (KeyCode::Up, _) => {
                self.insert_change_broken = true;
                cmds.push(Command::Select(SelectionTransform::MoveLine {
                    dir: Direction::Backward,
                    count: 1,
                    behavior: MoveBehavior::Move,
                }));
            }
            (KeyCode::Down, _) => {
                self.insert_change_broken = true;
                cmds.push(Command::Select(SelectionTransform::MoveLine {
                    dir: Direction::Forward,
                    count: 1,
                    behavior: MoveBehavior::Move,
                }));
            }
            (KeyCode::Home, _) => {
                self.insert_change_broken = true;
                cmds.push(Command::Select(SelectionTransform::GotoLineStart {
                    behavior: MoveBehavior::Move,
                }));
            }
            (KeyCode::End, _) => {
                self.insert_change_broken = true;
                cmds.push(Command::Select(SelectionTransform::GotoLineEnd {
                    behavior: MoveBehavior::Move,
                }));
            }
            (KeyCode::Char(ch), mods)
                if !mods.contains(Modifiers::CTRL) && !mods.contains(Modifiers::ALT) =>
            {
                cmds.push(Command::Edit(EditCommand::InsertText(ch.to_string())));
            }
            _ => {}
        }
        cmds
    }

    fn emit_operator_on_motion(
        &mut self,
        op: VimOperator,
        reg: char,
        mark_linewise_edit: bool,
        ensure_linewise_transform: bool,
        motion: SelectionTransform,
    ) -> SmallVec<[Command; 4]> {
        if op == VimOperator::Change {
            let mut setup = vec![
                Command::History(HistoryCommand::BeginTransaction),
                Command::SetMode(Mode::Insert),
                Command::Select(SelectionTransform::CollapseToCursor),
                Command::Select(motion),
            ];
            if ensure_linewise_transform {
                setup.push(Command::Select(SelectionTransform::EnsureLinewiseSelection));
            }
            setup.push(Command::Edit(op.to_edit(reg, mark_linewise_edit)));
            return self.begin_insert_session(setup);
        }

        let mut cmds: SmallVec<[Command; 4]> = smallvec![
            Command::SetMode(Mode::Insert),
            Command::Select(SelectionTransform::CollapseToCursor),
            Command::Select(motion),
        ];
        if ensure_linewise_transform {
            cmds.push(Command::Select(SelectionTransform::EnsureLinewiseSelection));
        }
        cmds.push(Command::Edit(op.to_edit(reg, mark_linewise_edit)));
        if matches!(
            op,
            VimOperator::Yank | VimOperator::Indent | VimOperator::Outdent | VimOperator::Case(_)
        ) {
            cmds.push(Command::Select(SelectionTransform::PlacePointAtStart));
        }
        cmds.push(Command::SetMode(Mode::Normal));

        if op != VimOperator::Yank {
            self.record_normal_change();
        }
        cmds
    }

    fn emit_operator_linewise(
        &mut self,
        op: VimOperator,
        reg: char,
        count: u32,
    ) -> SmallVec<[Command; 4]> {
        if op == VimOperator::Change {
            return self.begin_insert_session([
                Command::History(HistoryCommand::BeginTransaction),
                Command::SetMode(Mode::Insert),
                Command::Select(SelectionTransform::CollapseToCursor),
                Command::Select(SelectionTransform::SelectLine { count }),
                Command::Edit(op.to_edit(reg, true)),
            ]);
        }

        let mut cmds: SmallVec<[Command; 4]> = smallvec![
            Command::Select(SelectionTransform::SelectLine { count }),
            Command::Edit(op.to_edit(reg, true)),
        ];
        if matches!(
            op,
            VimOperator::Yank | VimOperator::Indent | VimOperator::Outdent | VimOperator::Case(_)
        ) {
            cmds.push(Command::Select(SelectionTransform::PlacePointAtStart));
        }
        if op != VimOperator::Yank {
            self.record_normal_change();
        }
        cmds
    }

    fn on_key_visual(&mut self, key: KeyEvent) -> SmallVec<[Command; 4]> {
        if self.pending != PendingState::None {
            let pending = std::mem::replace(&mut self.pending, PendingState::None);
            return self.on_key_visual_pending(pending, key);
        }

        if !key.modifiers.contains(Modifiers::CTRL)
            && !key.modifiers.contains(Modifiers::ALT)
            && let KeyCode::Char(d @ '0'..='9') = key.code
            && (d != '0' || self.count.is_some())
        {
            let digit = d.to_digit(10).unwrap_or(0);
            self.count = Some(
                self.count
                    .unwrap_or(0)
                    .saturating_mul(10)
                    .saturating_add(digit),
            );
            return SmallVec::new();
        }

        let alt = key.modifiers.contains(Modifiers::ALT);
        let ctrl = key.modifiers.contains(Modifiers::CTRL);
        let mut cmds = SmallVec::new();

        match (key.code, alt, ctrl) {
            (KeyCode::Escape, false, false) => {
                self.clear_prefixes();
                self.mode = Mode::Normal;
                self.visual_line = false;
                cmds.push(Command::SetMode(Mode::Normal));
                cmds.push(Command::Select(SelectionTransform::CollapseToCursor));
                return cmds;
            }
            (KeyCode::Char('v'), false, false) => {
                self.clear_prefixes();
                if self.visual_line {
                    self.visual_line = false;
                } else {
                    self.mode = Mode::Normal;
                    cmds.push(Command::SetMode(Mode::Normal));
                    cmds.push(Command::Select(SelectionTransform::CollapseToCursor));
                }
                return cmds;
            }
            (KeyCode::Char('V'), false, false) => {
                self.clear_prefixes();
                if !self.visual_line {
                    self.visual_line = true;
                    cmds.push(Command::Select(SelectionTransform::EnsureLinewiseSelection));
                } else {
                    self.mode = Mode::Normal;
                    self.visual_line = false;
                    cmds.push(Command::SetMode(Mode::Normal));
                    cmds.push(Command::Select(SelectionTransform::CollapseToCursor));
                }
                return cmds;
            }
            (KeyCode::Char('"'), false, false) => {
                self.pending = PendingState::Register;
                return cmds;
            }
            (KeyCode::Char('g'), false, false) => {
                self.pending = PendingState::VisualGPrefix;
                return cmds;
            }
            (KeyCode::Char('f'), false, false) => {
                self.pending = PendingState::VisualFindChar {
                    dir: Direction::Forward,
                    inclusive: true,
                };
                return cmds;
            }
            (KeyCode::Char('F'), false, false) => {
                self.pending = PendingState::VisualFindChar {
                    dir: Direction::Backward,
                    inclusive: true,
                };
                return cmds;
            }
            (KeyCode::Char('t'), false, false) => {
                self.pending = PendingState::VisualFindChar {
                    dir: Direction::Forward,
                    inclusive: false,
                };
                return cmds;
            }
            (KeyCode::Char('T'), false, false) => {
                self.pending = PendingState::VisualFindChar {
                    dir: Direction::Backward,
                    inclusive: false,
                };
                return cmds;
            }
            (KeyCode::Char('i'), false, false) => {
                self.pending = PendingState::VisualTextObject(TextObjectScope::Inside);
                return cmds;
            }
            (KeyCode::Char('a'), false, false) => {
                self.pending = PendingState::VisualTextObject(TextObjectScope::Around);
                return cmds;
            }
            (KeyCode::Char('o'), false, false) => {
                self.clear_prefixes();
                cmds.push(Command::Select(SelectionTransform::FlipDirection));
            }
            (KeyCode::Char('o'), true, false) => {
                self.clear_prefixes();
                cmds.push(Command::Select(SelectionTransform::ExpandSyntax));
            }
            (KeyCode::Char('i'), true, false) => {
                self.clear_prefixes();
                cmds.push(Command::Select(SelectionTransform::ShrinkSyntax));
            }

            // Visual operators
            (KeyCode::Char('d' | 'x'), false, false) => {
                let reg = self.take_register();
                let linewise = self.visual_line;
                self.clear_prefixes();
                self.mode = Mode::Normal;
                self.visual_line = false;
                let edit = if linewise {
                    EditCommand::DeleteSelectionLinewise {
                        register: Some(reg),
                    }
                } else {
                    EditCommand::DeleteSelection {
                        register: Some(reg),
                    }
                };
                cmds.push(Command::Edit(edit));
                cmds.push(Command::SetMode(Mode::Normal));
                self.record_normal_change();
                return cmds;
            }
            (KeyCode::Char('c' | 's'), false, false) => {
                let reg = self.take_register();
                let linewise = self.visual_line;
                self.clear_prefixes();
                return self.begin_insert_session([
                    Command::History(HistoryCommand::BeginTransaction),
                    Command::SetMode(Mode::Insert),
                    Command::Edit(VimOperator::Change.to_edit(reg, linewise)),
                ]);
            }
            (KeyCode::Char('y'), false, false) => {
                let reg = self.take_register();
                let linewise = self.visual_line;
                self.clear_prefixes();
                self.mode = Mode::Normal;
                self.visual_line = false;
                let edit = if linewise {
                    EditCommand::YankLinewise { register: reg }
                } else {
                    EditCommand::Yank { register: reg }
                };
                cmds.push(Command::Edit(edit));
                cmds.push(Command::Select(SelectionTransform::PlacePointAtStart));
                cmds.push(Command::SetMode(Mode::Normal));
                return cmds;
            }
            (KeyCode::Char('>'), false, false) => {
                let count = self.take_count();
                self.clear_prefixes();
                self.mode = Mode::Normal;
                self.visual_line = false;
                cmds.push(Command::Edit(EditCommand::Indent { count }));
                cmds.push(Command::Select(SelectionTransform::PlacePointAtStart));
                cmds.push(Command::SetMode(Mode::Normal));
                self.record_normal_change();
                return cmds;
            }
            (KeyCode::Char('<'), false, false) => {
                let count = self.take_count();
                self.clear_prefixes();
                self.mode = Mode::Normal;
                self.visual_line = false;
                cmds.push(Command::Edit(EditCommand::Outdent { count }));
                cmds.push(Command::Select(SelectionTransform::PlacePointAtStart));
                cmds.push(Command::SetMode(Mode::Normal));
                self.record_normal_change();
                return cmds;
            }
            (KeyCode::Char('~'), false, false) => {
                self.clear_prefixes();
                self.mode = Mode::Normal;
                self.visual_line = false;
                cmds.push(Command::Edit(EditCommand::SwitchCase {
                    mode: CaseMode::Toggle,
                }));
                cmds.push(Command::Select(SelectionTransform::PlacePointAtStart));
                cmds.push(Command::SetMode(Mode::Normal));
                self.record_normal_change();
                return cmds;
            }
            (KeyCode::Char('u'), false, false) => {
                self.clear_prefixes();
                self.mode = Mode::Normal;
                self.visual_line = false;
                cmds.push(Command::Edit(EditCommand::SwitchCase {
                    mode: CaseMode::Lower,
                }));
                cmds.push(Command::Select(SelectionTransform::PlacePointAtStart));
                cmds.push(Command::SetMode(Mode::Normal));
                self.record_normal_change();
                return cmds;
            }
            (KeyCode::Char('U'), false, false) => {
                self.clear_prefixes();
                self.mode = Mode::Normal;
                self.visual_line = false;
                cmds.push(Command::Edit(EditCommand::SwitchCase {
                    mode: CaseMode::Upper,
                }));
                cmds.push(Command::Select(SelectionTransform::PlacePointAtStart));
                cmds.push(Command::SetMode(Mode::Normal));
                self.record_normal_change();
                return cmds;
            }
            (KeyCode::Char('J'), false, false) => {
                self.clear_prefixes();
                self.mode = Mode::Normal;
                self.visual_line = false;
                cmds.push(Command::Edit(EditCommand::JoinLines));
                cmds.push(Command::Select(SelectionTransform::PlacePointAtStart));
                cmds.push(Command::SetMode(Mode::Normal));
                self.record_normal_change();
                return cmds;
            }

            // Visual motions
            _ => {
                if let Some(transform) = self.decode_motion(key, MoveBehavior::Extend, None) {
                    cmds.push(Command::Select(transform));
                } else {
                    self.clear_prefixes();
                }
            }
        }

        if self.visual_line && !cmds.is_empty() {
            cmds.push(Command::Select(SelectionTransform::EnsureLinewiseSelection));
        }
        cmds
    }

    fn on_key_visual_pending(
        &mut self,
        pending: PendingState,
        key: KeyEvent,
    ) -> SmallVec<[Command; 4]> {
        let mut cmds = SmallVec::new();
        match pending {
            PendingState::Register => {
                if let Some(ch) = plain_char(key) {
                    self.register = Some(ch);
                } else {
                    self.clear_prefixes();
                }
            }
            PendingState::VisualTextObject(scope) => {
                self.clear_prefixes();
                if let Some(object) = plain_char(key).and_then(parse_vim_text_object) {
                    cmds.push(Command::Select(SelectionTransform::TextObject {
                        object,
                        scope,
                    }));
                }
            }
            PendingState::VisualFindChar { dir, inclusive } => {
                if let Some(ch) = plain_char(key) {
                    let count = self.take_count();
                    self.register = None;
                    self.last_find = Some(LastFindChar { ch, dir, inclusive });
                    cmds.push(Command::Select(SelectionTransform::FindChar {
                        ch,
                        dir,
                        inclusive,
                        count,
                        behavior: MoveBehavior::Extend,
                    }));
                } else {
                    self.clear_prefixes();
                }
            }
            PendingState::VisualGPrefix => {
                let explicit_count = self.take_explicit_count();
                self.register = None;
                match plain_char(key) {
                    Some('g') => cmds.push(Command::Select(SelectionTransform::GotoLine {
                        line_1_based: Some(explicit_count.unwrap_or(1)),
                        behavior: MoveBehavior::Extend,
                    })),
                    Some('e') => cmds.push(Command::Select(SelectionTransform::VimWordMotion {
                        motion: VimWordTarget::PrevEnd,
                        kind: WordKind::Word,
                        count: explicit_count.unwrap_or(1),
                        op_scope: None,
                        behavior: MoveBehavior::Extend,
                    })),
                    Some('E') => cmds.push(Command::Select(SelectionTransform::VimWordMotion {
                        motion: VimWordTarget::PrevEnd,
                        kind: WordKind::LongWord,
                        count: explicit_count.unwrap_or(1),
                        op_scope: None,
                        behavior: MoveBehavior::Extend,
                    })),
                    _ => {}
                }
            }
            _ => self.clear_prefixes(),
        }
        if self.visual_line && !cmds.is_empty() {
            cmds.push(Command::Select(SelectionTransform::EnsureLinewiseSelection));
        }
        cmds
    }

    fn on_key_pending(&mut self, pending: PendingState, key: KeyEvent) -> SmallVec<[Command; 4]> {
        let mut cmds = SmallVec::new();
        match pending {
            PendingState::None => unreachable!(),
            PendingState::Register => {
                if let Some(ch) = plain_char(key) {
                    self.register = Some(ch);
                } else {
                    self.clear_prefixes();
                }
            }
            PendingState::ReplaceChar => {
                let count = self.take_count();
                self.register = None;
                if let Some(ch) = plain_char(key) {
                    cmds.push(Command::Edit(EditCommand::ReplaceCharsAtCursor {
                        ch,
                        count,
                    }));
                    self.record_normal_change();
                }
            }
            PendingState::FindChar { dir, inclusive } => {
                if let Some(ch) = plain_char(key) {
                    let count = self.take_count();
                    self.register = None;
                    self.last_find = Some(LastFindChar { ch, dir, inclusive });
                    cmds.push(Command::Select(SelectionTransform::FindChar {
                        ch,
                        dir,
                        inclusive,
                        count,
                        behavior: MoveBehavior::Move,
                    }));
                    cmds.push(Command::Select(SelectionTransform::CollapseToCursor));
                } else {
                    self.clear_prefixes();
                }
            }
            PendingState::GPrefix => {
                if let Some(ch) = plain_char(key) {
                    match ch {
                        'g' => {
                            let line = self.take_explicit_count().unwrap_or(1);
                            self.register = None;
                            cmds.push(Command::Select(SelectionTransform::GotoLine {
                                line_1_based: Some(line),
                                behavior: MoveBehavior::Move,
                            }));
                        }
                        'e' => {
                            let count = self.take_count();
                            self.register = None;
                            cmds.push(Command::Select(SelectionTransform::VimWordMotion {
                                motion: VimWordTarget::PrevEnd,
                                kind: WordKind::Word,
                                count,
                                op_scope: None,
                                behavior: MoveBehavior::Move,
                            }));
                        }
                        'E' => {
                            let count = self.take_count();
                            self.register = None;
                            cmds.push(Command::Select(SelectionTransform::VimWordMotion {
                                motion: VimWordTarget::PrevEnd,
                                kind: WordKind::LongWord,
                                count,
                                op_scope: None,
                                behavior: MoveBehavior::Move,
                            }));
                        }
                        '~' => {
                            self.pending =
                                PendingState::Operator(VimOperator::Case(CaseMode::Toggle));
                        }
                        'u' => {
                            self.pending =
                                PendingState::Operator(VimOperator::Case(CaseMode::Lower));
                        }
                        'U' => {
                            self.pending =
                                PendingState::Operator(VimOperator::Case(CaseMode::Upper));
                        }
                        'd' => self.navigate(&mut cmds, NavCommand::Definition),
                        'f' => self.navigate(&mut cmds, NavCommand::FileAtCursor),
                        'O' => self.navigate(&mut cmds, NavCommand::DocumentSymbols),
                        'W' => self.navigate(&mut cmds, NavCommand::WorkspaceSymbols),
                        '/' => self.navigate(&mut cmds, NavCommand::Grep),
                        'r' => self.pending = PendingState::GrPrefix,
                        _ => self.clear_prefixes(),
                    }
                } else {
                    self.clear_prefixes();
                }
            }
            PendingState::GrPrefix => match plain_char(key) {
                Some('r') => self.navigate(&mut cmds, NavCommand::References),
                Some('i') => self.navigate(&mut cmds, NavCommand::Implementation),
                Some('t') => self.navigate(&mut cmds, NavCommand::TypeDefinition),
                _ => self.clear_prefixes(),
            },
            PendingState::Bracket(dir) => {
                if plain_char(key) == Some('p') {
                    self.navigate(
                        &mut cmds,
                        match dir {
                            Direction::Backward => NavCommand::PrevPrompt,
                            Direction::Forward => NavCommand::NextPrompt,
                        },
                    );
                } else {
                    self.clear_prefixes();
                }
            }
            PendingState::Operator(op) => {
                if !key.modifiers.contains(Modifiers::CTRL)
                    && !key.modifiers.contains(Modifiers::ALT)
                    && let KeyCode::Char(d @ '0'..='9') = key.code
                    && (d != '0' || self.op_count.is_some())
                {
                    let digit = d.to_digit(10).unwrap_or(0);
                    self.op_count = Some(
                        self.op_count
                            .unwrap_or(0)
                            .saturating_mul(10)
                            .saturating_add(digit),
                    );
                    self.pending = PendingState::Operator(op);
                    return cmds;
                }

                if let Some(ch) = plain_char(key) {
                    if op.doubles_with(ch) {
                        let count = self.take_count();
                        let reg = self.take_register();
                        return self.emit_operator_linewise(op, reg, count);
                    }
                    match ch {
                        'g' => {
                            self.pending = PendingState::OperatorG(op);
                            return cmds;
                        }
                        'i' => {
                            self.pending = PendingState::OperatorTextObject {
                                op,
                                scope: TextObjectScope::Inside,
                            };
                            return cmds;
                        }
                        'a' => {
                            self.pending = PendingState::OperatorTextObject {
                                op,
                                scope: TextObjectScope::Around,
                            };
                            return cmds;
                        }
                        'f' => {
                            self.pending = PendingState::OperatorFindChar {
                                op,
                                dir: Direction::Forward,
                                inclusive: true,
                            };
                            return cmds;
                        }
                        'F' => {
                            self.pending = PendingState::OperatorFindChar {
                                op,
                                dir: Direction::Backward,
                                inclusive: true,
                            };
                            return cmds;
                        }
                        't' => {
                            self.pending = PendingState::OperatorFindChar {
                                op,
                                dir: Direction::Forward,
                                inclusive: false,
                            };
                            return cmds;
                        }
                        'T' => {
                            self.pending = PendingState::OperatorFindChar {
                                op,
                                dir: Direction::Backward,
                                inclusive: false,
                            };
                            return cmds;
                        }
                        _ => {}
                    }
                }

                // Linewise motions (`j`, `k`, `Up`, `Down`, `G`) under operator
                match (key.code, key.modifiers) {
                    (KeyCode::Char('j') | KeyCode::Down, Modifiers::NONE) => {
                        let count = self.take_count();
                        let reg = self.take_register();
                        return self.emit_operator_on_motion(
                            op,
                            reg,
                            true,
                            false,
                            SelectionTransform::SelectLineRange {
                                dir: Direction::Forward,
                                count,
                            },
                        );
                    }
                    (KeyCode::Char('k') | KeyCode::Up, Modifiers::NONE) => {
                        let count = self.take_count();
                        let reg = self.take_register();
                        return self.emit_operator_on_motion(
                            op,
                            reg,
                            true,
                            false,
                            SelectionTransform::SelectLineRange {
                                dir: Direction::Backward,
                                count,
                            },
                        );
                    }
                    (KeyCode::Char('G'), _) => {
                        let line = self.take_explicit_count();
                        let reg = self.take_register();
                        return self.emit_operator_on_motion(
                            op,
                            reg,
                            true,
                            true,
                            SelectionTransform::GotoLine {
                                line_1_based: line,
                                behavior: MoveBehavior::Extend,
                            },
                        );
                    }
                    _ => {}
                }

                if let Some(transform) = self.decode_motion(
                    key,
                    MoveBehavior::Extend,
                    op.motion_op().or(Some(VimMotionOp::Delete)),
                ) {
                    let reg = self.take_register();
                    return self.emit_operator_on_motion(op, reg, false, false, transform);
                }
                self.clear_prefixes();
            }
            PendingState::OperatorG(op) => match plain_char(key) {
                Some('g') => {
                    let line = self.take_explicit_count().unwrap_or(1);
                    let reg = self.take_register();
                    return self.emit_operator_on_motion(
                        op,
                        reg,
                        true,
                        true,
                        SelectionTransform::GotoLine {
                            line_1_based: Some(line),
                            behavior: MoveBehavior::Extend,
                        },
                    );
                }
                Some('e') => {
                    let count = self.take_count();
                    let reg = self.take_register();
                    return self.emit_operator_on_motion(
                        op,
                        reg,
                        false,
                        false,
                        SelectionTransform::VimWordMotion {
                            motion: VimWordTarget::PrevEnd,
                            kind: WordKind::Word,
                            count,
                            op_scope: op.motion_op().or(Some(VimMotionOp::Delete)),
                            behavior: MoveBehavior::Extend,
                        },
                    );
                }
                Some('E') => {
                    let count = self.take_count();
                    let reg = self.take_register();
                    return self.emit_operator_on_motion(
                        op,
                        reg,
                        false,
                        false,
                        SelectionTransform::VimWordMotion {
                            motion: VimWordTarget::PrevEnd,
                            kind: WordKind::LongWord,
                            count,
                            op_scope: op.motion_op().or(Some(VimMotionOp::Delete)),
                            behavior: MoveBehavior::Extend,
                        },
                    );
                }
                _ => self.clear_prefixes(),
            },
            PendingState::OperatorFindChar { op, dir, inclusive } => {
                if let Some(ch) = plain_char(key) {
                    let count = self.take_count();
                    let reg = self.take_register();
                    self.last_find = Some(LastFindChar { ch, dir, inclusive });
                    return self.emit_operator_on_motion(
                        op,
                        reg,
                        false,
                        false,
                        SelectionTransform::FindChar {
                            ch,
                            dir,
                            inclusive,
                            count,
                            behavior: MoveBehavior::Extend,
                        },
                    );
                }
                self.clear_prefixes();
            }
            PendingState::OperatorTextObject { op, scope } => {
                if let Some(object) = plain_char(key).and_then(parse_vim_text_object) {
                    let _ = self.take_explicit_count();
                    let reg = self.take_register();
                    return self.emit_operator_on_motion(
                        op,
                        reg,
                        false,
                        false,
                        SelectionTransform::TextObject { object, scope },
                    );
                }
                self.clear_prefixes();
            }
            PendingState::VisualTextObject(_)
            | PendingState::VisualGPrefix
            | PendingState::VisualFindChar { .. } => self.clear_prefixes(),
        }
        cmds
    }

    fn decode_motion(
        &mut self,
        key: KeyEvent,
        behavior: MoveBehavior,
        op_scope: Option<VimMotionOp>,
    ) -> Option<SelectionTransform> {
        let alt = key.modifiers.contains(Modifiers::ALT);
        let ctrl = key.modifiers.contains(Modifiers::CTRL);
        let clamp_eol = self.mode == Mode::Normal && op_scope.is_none();

        let t = match (key.code, alt, ctrl) {
            (KeyCode::Char('h') | KeyCode::Left, false, false) => {
                let count = self.take_count();
                SelectionTransform::MoveGraphemeOnLine {
                    dir: Direction::Backward,
                    count,
                    behavior,
                    clamp_before_eol: clamp_eol,
                }
            }
            (KeyCode::Char('l') | KeyCode::Right, false, false) => {
                let count = self.take_count();
                SelectionTransform::MoveGraphemeOnLine {
                    dir: Direction::Forward,
                    count,
                    behavior,
                    clamp_before_eol: clamp_eol,
                }
            }
            (KeyCode::Char('j') | KeyCode::Down, false, false) => {
                let count = self.take_count();
                SelectionTransform::MoveLine {
                    dir: Direction::Forward,
                    count,
                    behavior,
                }
            }
            (KeyCode::Char('k') | KeyCode::Up, false, false) => {
                let count = self.take_count();
                SelectionTransform::MoveLine {
                    dir: Direction::Backward,
                    count,
                    behavior,
                }
            }
            (KeyCode::Char('0') | KeyCode::Home, false, false) => {
                self.count = None;
                self.op_count = None;
                SelectionTransform::GotoLineStart { behavior }
            }
            (KeyCode::Char('^'), false, false) => {
                self.count = None;
                self.op_count = None;
                SelectionTransform::GotoFirstNonBlank { behavior }
            }
            (KeyCode::Char('$') | KeyCode::End, false, false) => {
                self.count = None;
                self.op_count = None;
                SelectionTransform::GotoLineEnd { behavior }
            }
            (KeyCode::Char('G'), false, false) => {
                let line_1_based = self.take_explicit_count();
                SelectionTransform::GotoLine {
                    line_1_based,
                    behavior,
                }
            }
            (KeyCode::Char('w'), false, false) => {
                let count = self.take_count();
                SelectionTransform::VimWordMotion {
                    motion: VimWordTarget::NextStart,
                    kind: WordKind::Word,
                    count,
                    op_scope,
                    behavior,
                }
            }
            (KeyCode::Char('W'), false, false) => {
                let count = self.take_count();
                SelectionTransform::VimWordMotion {
                    motion: VimWordTarget::NextStart,
                    kind: WordKind::LongWord,
                    count,
                    op_scope,
                    behavior,
                }
            }
            (KeyCode::Char('e'), false, false) => {
                let count = self.take_count();
                SelectionTransform::VimWordMotion {
                    motion: VimWordTarget::NextEnd,
                    kind: WordKind::Word,
                    count,
                    op_scope,
                    behavior,
                }
            }
            (KeyCode::Char('E'), false, false) => {
                let count = self.take_count();
                SelectionTransform::VimWordMotion {
                    motion: VimWordTarget::NextEnd,
                    kind: WordKind::LongWord,
                    count,
                    op_scope,
                    behavior,
                }
            }
            (KeyCode::Char('b'), false, false) => {
                let count = self.take_count();
                SelectionTransform::VimWordMotion {
                    motion: VimWordTarget::PrevStart,
                    kind: WordKind::Word,
                    count,
                    op_scope,
                    behavior,
                }
            }
            (KeyCode::Char('B'), false, false) => {
                let count = self.take_count();
                SelectionTransform::VimWordMotion {
                    motion: VimWordTarget::PrevStart,
                    kind: WordKind::LongWord,
                    count,
                    op_scope,
                    behavior,
                }
            }
            (KeyCode::Char(';'), false, false) => {
                let count = self.take_count();
                let last = self.last_find?;
                SelectionTransform::FindChar {
                    ch: last.ch,
                    dir: last.dir,
                    inclusive: last.inclusive,
                    count,
                    behavior,
                }
            }
            (KeyCode::Char(','), false, false) => {
                let count = self.take_count();
                let last = self.last_find?;
                let rev_dir = match last.dir {
                    Direction::Forward => Direction::Backward,
                    Direction::Backward => Direction::Forward,
                };
                SelectionTransform::FindChar {
                    ch: last.ch,
                    dir: rev_dir,
                    inclusive: last.inclusive,
                    count,
                    behavior,
                }
            }
            (KeyCode::Char('%'), false, false) => {
                self.count = None;
                self.op_count = None;
                SelectionTransform::GotoMatchingBracket { behavior }
            }
            (KeyCode::Char('{'), false, false) => {
                let count = self.take_count();
                SelectionTransform::MoveParagraph {
                    dir: Direction::Backward,
                    count,
                    behavior,
                }
            }
            (KeyCode::Char('}'), false, false) => {
                let count = self.take_count();
                SelectionTransform::MoveParagraph {
                    dir: Direction::Forward,
                    count,
                    behavior,
                }
            }
            (KeyCode::Char('n'), false, false) => {
                let count = self.take_count();
                SelectionTransform::SearchNext {
                    dir: Direction::Forward,
                    count,
                    behavior,
                }
            }
            (KeyCode::Char('N'), false, false) => {
                let count = self.take_count();
                SelectionTransform::SearchNext {
                    dir: Direction::Backward,
                    count,
                    behavior,
                }
            }
            (KeyCode::PageUp, false, false) | (KeyCode::Char('b'), false, true) => {
                let count = self.take_count().saturating_mul(20);
                SelectionTransform::MoveLine {
                    dir: Direction::Backward,
                    count,
                    behavior,
                }
            }
            (KeyCode::PageDown, false, false) | (KeyCode::Char('f'), false, true) => {
                let count = self.take_count().saturating_mul(20);
                SelectionTransform::MoveLine {
                    dir: Direction::Forward,
                    count,
                    behavior,
                }
            }
            (KeyCode::Char('u'), false, true) => {
                let count = self.take_count().saturating_mul(10);
                SelectionTransform::MoveLine {
                    dir: Direction::Backward,
                    count,
                    behavior,
                }
            }
            (KeyCode::Char('d'), false, true) => {
                let count = self.take_count().saturating_mul(10);
                SelectionTransform::MoveLine {
                    dir: Direction::Forward,
                    count,
                    behavior,
                }
            }
            _ => return None,
        };
        Some(t)
    }
}

fn plain_char(key: KeyEvent) -> Option<char> {
    match key.code {
        KeyCode::Char(ch)
            if !key.modifiers.contains(Modifiers::CTRL)
                && !key.modifiers.contains(Modifiers::ALT) =>
        {
            Some(ch)
        }
        _ => None,
    }
}

fn parse_vim_text_object(ch: char) -> Option<TextObject> {
    match ch {
        'w' => Some(TextObject::Word(WordKind::Word)),
        'W' => Some(TextObject::Word(WordKind::LongWord)),
        'p' => Some(TextObject::Paragraph),
        'f' => Some(TextObject::Syntax(SyntaxNodeKind::Function)),
        'a' => Some(TextObject::Syntax(SyntaxNodeKind::Parameter)),
        't' => Some(TextObject::Syntax(SyntaxNodeKind::Type)),
        'c' => Some(TextObject::Syntax(SyntaxNodeKind::Comment)),
        's' => Some(TextObject::Syntax(SyntaxNodeKind::Statement)),
        '(' | ')' | 'b' => Some(TextObject::SurroundingPair('(', ')')),
        '[' | ']' => Some(TextObject::SurroundingPair('[', ']')),
        '{' | '}' | 'B' => Some(TextObject::SurroundingPair('{', '}')),
        '<' | '>' => Some(TextObject::SurroundingPair('<', '>')),
        '"' => Some(TextObject::SurroundingPair('"', '"')),
        '\'' => Some(TextObject::SurroundingPair('\'', '\'')),
        '`' => Some(TextObject::SurroundingPair('`', '`')),
        _ => None,
    }
}

impl Dialect for VimDialect {
    fn mode(&self) -> Mode {
        self.mode
    }

    fn has_pending_input(&self) -> bool {
        self.pending != PendingState::None
            || self.count.is_some()
            || self.op_count.is_some()
            || self.register.is_some()
    }

    fn reset(&mut self) {
        self.mode = Mode::Normal;
        self.visual_line = false;
        self.change_keys.clear();
        self.change_count = None;
        self.change_done = false;
        self.insert_change_broken = false;
        self.clear_prefixes();
    }

    fn on_key(&mut self, key: KeyEvent) -> SmallVec<[Command; 4]> {
        let idle = self.mode == Mode::Normal && self.pending == PendingState::None;
        if idle && plain_char(key) == Some('.') {
            return self.repeat_last_change();
        }
        if idle && !self.has_pending_input() {
            self.change_keys.clear();
            self.change_count = None;
        }

        let counts_before = (self.count, self.op_count);
        let cmds = self.dispatch_key(key);
        let typed_count_digit = matches!(key.code, KeyCode::Char('0'..='9'))
            && (self.count, self.op_count) != counts_before
            && (self.count.is_some() || self.op_count.is_some());
        if !typed_count_digit {
            self.change_keys.push(key);
        }
        if std::mem::take(&mut self.change_done) {
            self.last_change = Some(RecordedChange {
                keys: std::mem::take(&mut self.change_keys),
                count: self.change_count.take(),
            });
        }
        cmds
    }
}

impl VimDialect {
    fn on_key_normal(&mut self, key: KeyEvent) -> SmallVec<[Command; 4]> {
        if !key.modifiers.contains(Modifiers::CTRL)
            && !key.modifiers.contains(Modifiers::ALT)
            && let KeyCode::Char(d @ '0'..='9') = key.code
            && (d != '0' || self.count.is_some())
        {
            let digit = d.to_digit(10).unwrap_or(0);
            self.count = Some(
                self.count
                    .unwrap_or(0)
                    .saturating_mul(10)
                    .saturating_add(digit),
            );
            return SmallVec::new();
        }

        let alt = key.modifiers.contains(Modifiers::ALT);
        let ctrl = key.modifiers.contains(Modifiers::CTRL);
        let mut cmds = SmallVec::new();

        match (key.code, alt, ctrl) {
            // Prefix / operator starters
            (KeyCode::Char('"'), false, false) => self.pending = PendingState::Register,
            (KeyCode::Char('g'), false, false) => self.pending = PendingState::GPrefix,
            (KeyCode::Char('r'), false, false) => self.pending = PendingState::ReplaceChar,
            (KeyCode::Char('['), false, false) => {
                self.pending = PendingState::Bracket(Direction::Backward)
            }
            (KeyCode::Char(']'), false, false) => {
                self.pending = PendingState::Bracket(Direction::Forward)
            }
            (KeyCode::Char('K'), false, false) => self.navigate(&mut cmds, NavCommand::Hover),
            (KeyCode::Char('o'), false, true) => self.navigate(&mut cmds, NavCommand::JumpBack),
            (KeyCode::Char('i'), false, true) | (KeyCode::Tab, false, false) => {
                self.navigate(&mut cmds, NavCommand::JumpForward)
            }
            (KeyCode::Char('d'), false, false) => {
                self.pending = PendingState::Operator(VimOperator::Delete)
            }
            (KeyCode::Char('c'), false, false) => {
                self.pending = PendingState::Operator(VimOperator::Change)
            }
            (KeyCode::Char('y'), false, false) => {
                self.pending = PendingState::Operator(VimOperator::Yank)
            }
            (KeyCode::Char('>'), false, false) => {
                self.pending = PendingState::Operator(VimOperator::Indent)
            }
            (KeyCode::Char('<'), false, false) => {
                self.pending = PendingState::Operator(VimOperator::Outdent)
            }
            (KeyCode::Char('f'), false, false) => {
                self.pending = PendingState::FindChar {
                    dir: Direction::Forward,
                    inclusive: true,
                };
            }
            (KeyCode::Char('F'), false, false) => {
                self.pending = PendingState::FindChar {
                    dir: Direction::Backward,
                    inclusive: true,
                };
            }
            (KeyCode::Char('t'), false, false) => {
                self.pending = PendingState::FindChar {
                    dir: Direction::Forward,
                    inclusive: false,
                };
            }
            (KeyCode::Char('T'), false, false) => {
                self.pending = PendingState::FindChar {
                    dir: Direction::Backward,
                    inclusive: false,
                };
            }

            // Visual modes
            (KeyCode::Char('v'), false, false) => {
                self.clear_prefixes();
                self.mode = Mode::Select;
                self.visual_line = false;
                cmds.push(Command::SetMode(Mode::Select));
            }
            (KeyCode::Char('V'), false, false) => {
                self.clear_prefixes();
                self.mode = Mode::Select;
                self.visual_line = true;
                cmds.push(Command::SetMode(Mode::Select));
                cmds.push(Command::Select(SelectionTransform::SelectLine { count: 1 }));
            }

            // Syntax expansion/shrinkage in Normal mode
            (KeyCode::Char('o'), true, false) => {
                self.clear_prefixes();
                cmds.push(Command::Select(SelectionTransform::ExpandSyntax));
            }
            (KeyCode::Char('i'), true, false) => {
                self.clear_prefixes();
                cmds.push(Command::Select(SelectionTransform::ShrinkSyntax));
            }

            // Insert mode entry
            (KeyCode::Char('i'), false, false) => {
                self.clear_prefixes();
                return self.begin_insert_session([
                    Command::History(HistoryCommand::BeginTransaction),
                    Command::SetMode(Mode::Insert),
                    Command::Select(SelectionTransform::PlacePointAtStart),
                ]);
            }
            (KeyCode::Char('a'), false, false) => {
                self.clear_prefixes();
                return self.begin_insert_session([
                    Command::History(HistoryCommand::BeginTransaction),
                    Command::SetMode(Mode::Insert),
                    Command::Select(SelectionTransform::PlacePointAtEnd),
                ]);
            }
            (KeyCode::Char('I'), false, false) => {
                self.clear_prefixes();
                return self.begin_insert_session([
                    Command::History(HistoryCommand::BeginTransaction),
                    Command::Select(SelectionTransform::GotoFirstNonBlank {
                        behavior: MoveBehavior::Move,
                    }),
                    Command::SetMode(Mode::Insert),
                    Command::Select(SelectionTransform::PlacePointAtStart),
                ]);
            }
            (KeyCode::Char('A'), false, false) => {
                self.clear_prefixes();
                return self.begin_insert_session([
                    Command::History(HistoryCommand::BeginTransaction),
                    Command::Select(SelectionTransform::GotoLineEnd {
                        behavior: MoveBehavior::Move,
                    }),
                    Command::SetMode(Mode::Insert),
                    Command::Select(SelectionTransform::PlacePointAtEnd),
                ]);
            }
            (KeyCode::Char('o'), false, false) => {
                self.clear_prefixes();
                return self.begin_insert_session([
                    Command::History(HistoryCommand::BeginTransaction),
                    Command::SetMode(Mode::Insert),
                    Command::Edit(EditCommand::OpenLine {
                        direction: Direction::Forward,
                    }),
                ]);
            }
            (KeyCode::Char('O'), false, false) => {
                self.clear_prefixes();
                return self.begin_insert_session([
                    Command::History(HistoryCommand::BeginTransaction),
                    Command::SetMode(Mode::Insert),
                    Command::Edit(EditCommand::OpenLine {
                        direction: Direction::Backward,
                    }),
                ]);
            }

            // Single-key edit shortcuts
            (KeyCode::Char('x'), false, false) => {
                let count = self.take_count();
                let reg = self.take_register();
                return self.emit_operator_on_motion(
                    VimOperator::Delete,
                    reg,
                    false,
                    false,
                    SelectionTransform::MoveGraphemeOnLine {
                        dir: Direction::Forward,
                        count,
                        behavior: MoveBehavior::Extend,
                        clamp_before_eol: false,
                    },
                );
            }
            (KeyCode::Char('X'), false, false) => {
                let count = self.take_count();
                let reg = self.take_register();
                return self.emit_operator_on_motion(
                    VimOperator::Delete,
                    reg,
                    false,
                    false,
                    SelectionTransform::MoveGraphemeOnLine {
                        dir: Direction::Backward,
                        count,
                        behavior: MoveBehavior::Extend,
                        clamp_before_eol: false,
                    },
                );
            }
            (KeyCode::Char('D'), false, false) => {
                let _ = self.take_explicit_count();
                let reg = self.take_register();
                return self.emit_operator_on_motion(
                    VimOperator::Delete,
                    reg,
                    false,
                    false,
                    SelectionTransform::GotoLineEnd {
                        behavior: MoveBehavior::Extend,
                    },
                );
            }
            (KeyCode::Char('C'), false, false) => {
                let _ = self.take_explicit_count();
                let reg = self.take_register();
                return self.emit_operator_on_motion(
                    VimOperator::Change,
                    reg,
                    false,
                    false,
                    SelectionTransform::GotoLineEnd {
                        behavior: MoveBehavior::Extend,
                    },
                );
            }
            (KeyCode::Char('s'), false, false) => {
                let count = self.take_count();
                let reg = self.take_register();
                return self.emit_operator_on_motion(
                    VimOperator::Change,
                    reg,
                    false,
                    false,
                    SelectionTransform::MoveGraphemeOnLine {
                        dir: Direction::Forward,
                        count,
                        behavior: MoveBehavior::Extend,
                        clamp_before_eol: false,
                    },
                );
            }
            (KeyCode::Char('S'), false, false) => {
                let count = self.take_count();
                let reg = self.take_register();
                return self.emit_operator_linewise(VimOperator::Change, reg, count);
            }
            (KeyCode::Char('Y'), false, false) => {
                let count = self.take_count();
                let reg = self.take_register();
                return self.emit_operator_linewise(VimOperator::Yank, reg, count);
            }
            (KeyCode::Char('J'), false, false) => {
                self.clear_prefixes();
                cmds.push(Command::Edit(EditCommand::JoinLines));
                self.record_normal_change();
            }
            (KeyCode::Char('~'), false, false) => {
                self.clear_prefixes();
                cmds.push(Command::Edit(EditCommand::SwitchCase {
                    mode: CaseMode::Toggle,
                }));
                cmds.push(Command::Select(SelectionTransform::MoveGraphemeOnLine {
                    dir: Direction::Forward,
                    count: 1,
                    behavior: MoveBehavior::Move,
                    clamp_before_eol: true,
                }));
                self.record_normal_change();
            }
            (KeyCode::Char('p'), false, false) => {
                let count = self.take_count();
                let reg = self.take_register();
                cmds.push(Command::Edit(EditCommand::Paste {
                    direction: Direction::Forward,
                    register: reg,
                    count,
                }));
                cmds.push(Command::Select(SelectionTransform::CollapseToCursor));
                self.record_normal_change();
            }
            (KeyCode::Char('P'), false, false) => {
                let count = self.take_count();
                let reg = self.take_register();
                cmds.push(Command::Edit(EditCommand::Paste {
                    direction: Direction::Backward,
                    register: reg,
                    count,
                }));
                cmds.push(Command::Select(SelectionTransform::CollapseToCursor));
                self.record_normal_change();
            }

            // History
            (KeyCode::Char('u'), false, false) => {
                let count = self.take_count();
                self.register = None;
                cmds.push(Command::History(HistoryCommand::Undo {
                    actor: Actor::Human,
                    count,
                }));
            }
            (KeyCode::Char('r'), false, true) => {
                let count = self.take_count();
                self.register = None;
                cmds.push(Command::History(HistoryCommand::Redo {
                    actor: Actor::Human,
                    count,
                }));
            }

            (KeyCode::Escape, false, false) => {
                self.clear_prefixes();
                cmds.push(Command::Select(SelectionTransform::CollapseToCursor));
            }

            // Normal motions
            _ => {
                if let Some(transform) = self.decode_motion(key, MoveBehavior::Move, None) {
                    self.register = None;
                    cmds.push(Command::Select(transform));
                    if matches!(key.code, KeyCode::Char('n' | 'N')) {
                        cmds.push(Command::Select(SelectionTransform::PlacePointAtStart));
                    } else if matches!(key.code, KeyCode::Char(';' | ',')) {
                        cmds.push(Command::Select(SelectionTransform::CollapseToCursor));
                    }
                } else {
                    self.clear_prefixes();
                }
            }
        }
        cmds
    }
}
