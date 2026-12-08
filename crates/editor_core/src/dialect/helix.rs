//! Helix keybinding dialect frontend.
//!
//! Compiles Helix key sequences (object-then-verb, count prefixes, `g`/`m`/`f`/`t`
//! sub-states, and modal insert sessions) into [`Command`] sequences.

use super::Dialect;
use crate::command::{
    Actor, CaseMode, Command, Direction, EditCommand, HistoryCommand, Mode, MoveBehavior,
    NavCommand, SelectionTransform, SyntaxNodeKind, TextObject, TextObjectScope, WordKind,
};
use crate::input::{KeyCode, KeyEvent, Modifiers};
use smallvec::{SmallVec, smallvec};

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
enum PendingState {
    #[default]
    None,
    Register,
    Goto,
    Match,
    TextObject(TextObjectScope),
    FindChar {
        dir: Direction,
        inclusive: bool,
    },
    ReplaceChar,
    Space,
    Bracket(Direction),
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
struct LastFindChar {
    ch: char,
    dir: Direction,
    inclusive: bool,
}

/// Stateful Helix keystroke compiler strictly separated from buffer state.
#[derive(Debug, Default)]
pub struct HelixDialect {
    mode: Mode,
    count: Option<u32>,
    register: Option<char>,
    pending: PendingState,
    last_find: Option<LastFindChar>,
}

impl HelixDialect {
    pub fn new() -> Self {
        Self::default()
    }

    fn take_count(&mut self) -> u32 {
        self.count.take().unwrap_or(1).max(1)
    }

    fn take_register(&mut self) -> char {
        self.register.take().unwrap_or('"')
    }

    fn clear_prefixes(&mut self) {
        self.count = None;
        self.register = None;
        self.pending = PendingState::None;
    }

    fn move_behavior(&self) -> MoveBehavior {
        match self.mode {
            Mode::Select => MoveBehavior::Extend,
            Mode::Normal | Mode::Insert => MoveBehavior::Move,
        }
    }

    fn on_key_insert(&mut self, key: KeyEvent) -> SmallVec<[Command; 4]> {
        let mut cmds = SmallVec::new();
        match (key.code, key.modifiers) {
            (KeyCode::Escape, _) => {
                self.mode = Mode::Normal;
                self.clear_prefixes();
                cmds.push(Command::SetMode(Mode::Normal));
                cmds.push(Command::History(HistoryCommand::CommitTransaction));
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
            (KeyCode::Left, _) => cmds.push(Command::Select(SelectionTransform::MoveGrapheme {
                dir: Direction::Backward,
                count: 1,
                behavior: MoveBehavior::Move,
            })),
            (KeyCode::Right, _) => cmds.push(Command::Select(SelectionTransform::MoveGrapheme {
                dir: Direction::Forward,
                count: 1,
                behavior: MoveBehavior::Move,
            })),
            (KeyCode::Up, _) => cmds.push(Command::Select(SelectionTransform::MoveLine {
                dir: Direction::Backward,
                count: 1,
                behavior: MoveBehavior::Move,
            })),
            (KeyCode::Down, _) => cmds.push(Command::Select(SelectionTransform::MoveLine {
                dir: Direction::Forward,
                count: 1,
                behavior: MoveBehavior::Move,
            })),
            (KeyCode::Home, _) => cmds.push(Command::Select(SelectionTransform::GotoLineStart {
                behavior: MoveBehavior::Move,
            })),
            (KeyCode::End, _) => cmds.push(Command::Select(SelectionTransform::GotoLineEnd {
                behavior: MoveBehavior::Move,
            })),
            (KeyCode::Char(ch), mods)
                if !mods.contains(Modifiers::CTRL) && !mods.contains(Modifiers::ALT) =>
            {
                cmds.push(Command::Edit(EditCommand::InsertText(ch.to_string())));
            }
            _ => {}
        }
        cmds
    }

    fn on_key_pending(&mut self, pending: PendingState, key: KeyEvent) -> SmallVec<[Command; 4]> {
        let mut cmds = SmallVec::new();
        let behavior = self.move_behavior();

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
                self.clear_prefixes();
                if let Some(ch) = plain_char(key) {
                    cmds.push(Command::Edit(EditCommand::ReplaceWithChar(ch)));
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
                        behavior,
                    }));
                } else {
                    self.clear_prefixes();
                }
            }
            PendingState::Goto => {
                let explicit_count = self.count.take();
                self.register = None;
                match plain_char(key) {
                    Some('g') => {
                        cmds.push(Command::Select(SelectionTransform::GotoLine {
                            line_1_based: Some(explicit_count.unwrap_or(1)),
                            behavior,
                        }));
                    }
                    Some('e') => {
                        cmds.push(Command::Select(SelectionTransform::GotoDocumentEnd {
                            behavior,
                        }));
                    }
                    Some('h') => {
                        cmds.push(Command::Select(SelectionTransform::GotoLineStart {
                            behavior,
                        }));
                    }
                    Some('l') => {
                        cmds.push(Command::Select(SelectionTransform::GotoLineEnd {
                            behavior,
                        }));
                    }
                    Some('s') => {
                        cmds.push(Command::Select(SelectionTransform::GotoFirstNonBlank {
                            behavior,
                        }));
                    }
                    Some('d') => cmds.push(Command::Navigate(NavCommand::Definition)),
                    Some('y') => cmds.push(Command::Navigate(NavCommand::TypeDefinition)),
                    Some('i') => cmds.push(Command::Navigate(NavCommand::Implementation)),
                    Some('r') => cmds.push(Command::Navigate(NavCommand::References)),
                    Some('f') => cmds.push(Command::Navigate(NavCommand::FileAtCursor)),
                    _ => {}
                }
            }
            PendingState::Space => {
                self.clear_prefixes();
                match plain_char(key) {
                    Some('s') => cmds.push(Command::Navigate(NavCommand::DocumentSymbols)),
                    Some('S') => cmds.push(Command::Navigate(NavCommand::WorkspaceSymbols)),
                    Some('/') => cmds.push(Command::Navigate(NavCommand::Grep)),
                    Some('k') => cmds.push(Command::Navigate(NavCommand::Hover)),
                    _ => {}
                }
            }
            PendingState::Bracket(dir) => {
                self.clear_prefixes();
                if plain_char(key) == Some('p') {
                    cmds.push(Command::Navigate(match dir {
                        Direction::Backward => NavCommand::PrevPrompt,
                        Direction::Forward => NavCommand::NextPrompt,
                    }));
                }
            }
            PendingState::Match => match plain_char(key) {
                Some('m') => {
                    self.clear_prefixes();
                    cmds.push(Command::Select(SelectionTransform::GotoMatchingBracket {
                        behavior,
                    }));
                }
                Some('i') => {
                    self.pending = PendingState::TextObject(TextObjectScope::Inside);
                }
                Some('a') => {
                    self.pending = PendingState::TextObject(TextObjectScope::Around);
                }
                _ => {
                    self.clear_prefixes();
                }
            },
            PendingState::TextObject(scope) => {
                self.clear_prefixes();
                if let Some(object) = plain_char(key).and_then(parse_text_object) {
                    cmds.push(Command::Select(SelectionTransform::TextObject {
                        object,
                        scope,
                    }));
                }
            }
        }
        cmds
    }
}

/// The character of an unmodified (or Shift-only) key; Ctrl/Alt chords abort pending states.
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

fn parse_text_object(ch: char) -> Option<TextObject> {
    match ch {
        'w' => Some(TextObject::Word(WordKind::Word)),
        'W' => Some(TextObject::Word(WordKind::LongWord)),
        'p' => Some(TextObject::Paragraph),
        'f' => Some(TextObject::Syntax(SyntaxNodeKind::Function)),
        'a' => Some(TextObject::Syntax(SyntaxNodeKind::Parameter)),
        'b' => Some(TextObject::Syntax(SyntaxNodeKind::Block)),
        't' => Some(TextObject::Syntax(SyntaxNodeKind::Type)),
        'c' => Some(TextObject::Syntax(SyntaxNodeKind::Comment)),
        's' => Some(TextObject::Syntax(SyntaxNodeKind::Statement)),
        '(' | ')' => Some(TextObject::SurroundingPair('(', ')')),
        '[' | ']' => Some(TextObject::SurroundingPair('[', ']')),
        '{' | '}' => Some(TextObject::SurroundingPair('{', '}')),
        '<' | '>' => Some(TextObject::SurroundingPair('<', '>')),
        '"' => Some(TextObject::SurroundingPair('"', '"')),
        '\'' => Some(TextObject::SurroundingPair('\'', '\'')),
        '`' => Some(TextObject::SurroundingPair('`', '`')),
        _ => None,
    }
}

impl Dialect for HelixDialect {
    fn mode(&self) -> Mode {
        self.mode
    }

    fn has_pending_input(&self) -> bool {
        self.pending != PendingState::None || self.count.is_some() || self.register.is_some()
    }

    fn reset(&mut self) {
        self.mode = Mode::Normal;
        self.clear_prefixes();
    }

    fn on_key(&mut self, key: KeyEvent) -> SmallVec<[Command; 4]> {
        if self.mode == Mode::Insert {
            return self.on_key_insert(key);
        }

        if self.pending != PendingState::None {
            let pending = std::mem::replace(&mut self.pending, PendingState::None);
            return self.on_key_pending(pending, key);
        }

        // Numeric count prefix in Normal/Select modes ('0' only continues an existing count).
        if !key.modifiers.contains(Modifiers::CTRL)
            && !key.modifiers.contains(Modifiers::ALT)
            && let KeyCode::Char(d @ '0'..='9') = key.code
            && (d != '0' || self.count.is_some())
        {
            let digit = d.to_digit(10).unwrap_or(0);
            let next = self
                .count
                .unwrap_or(0)
                .saturating_mul(10)
                .saturating_add(digit);
            self.count = Some(next);
            return SmallVec::new();
        }

        let behavior = self.move_behavior();
        let alt = key.modifiers.contains(Modifiers::ALT);
        let ctrl = key.modifiers.contains(Modifiers::CTRL);

        let mut cmds = SmallVec::new();

        match (key.code, alt, ctrl) {
            // Prefix / sub-state starters
            (KeyCode::Char('"'), false, false) => {
                self.pending = PendingState::Register;
            }
            (KeyCode::Char('g'), false, false) => {
                self.pending = PendingState::Goto;
            }
            (KeyCode::Char(' '), false, false) => {
                self.pending = PendingState::Space;
            }
            (KeyCode::Char('['), false, false) => {
                self.pending = PendingState::Bracket(Direction::Backward);
            }
            (KeyCode::Char(']'), false, false) => {
                self.pending = PendingState::Bracket(Direction::Forward);
            }
            (KeyCode::Char('o'), false, true) => {
                self.clear_prefixes();
                cmds.push(Command::Navigate(NavCommand::JumpBack));
            }
            (KeyCode::Char('i'), false, true) | (KeyCode::Tab, false, false) => {
                self.clear_prefixes();
                cmds.push(Command::Navigate(NavCommand::JumpForward));
            }
            (KeyCode::Char('m'), false, false) => {
                self.pending = PendingState::Match;
            }
            (KeyCode::Char('r'), false, false) => {
                self.pending = PendingState::ReplaceChar;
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
            (KeyCode::Char('.'), true, false) => {
                let count = self.take_count();
                if let Some(last) = self.last_find {
                    cmds.push(Command::Select(SelectionTransform::FindChar {
                        ch: last.ch,
                        dir: last.dir,
                        inclusive: last.inclusive,
                        count,
                        behavior,
                    }));
                }
            }

            // Basic cursor motions
            (KeyCode::Char('h') | KeyCode::Left, false, false) => {
                let count = self.take_count();
                cmds.push(Command::Select(SelectionTransform::MoveGrapheme {
                    dir: Direction::Backward,
                    count,
                    behavior,
                }));
            }
            (KeyCode::Char('l') | KeyCode::Right, false, false) => {
                let count = self.take_count();
                cmds.push(Command::Select(SelectionTransform::MoveGrapheme {
                    dir: Direction::Forward,
                    count,
                    behavior,
                }));
            }
            (KeyCode::Char('j') | KeyCode::Down, false, false) => {
                let count = self.take_count();
                cmds.push(Command::Select(SelectionTransform::MoveLine {
                    dir: Direction::Forward,
                    count,
                    behavior,
                }));
            }
            (KeyCode::Char('k') | KeyCode::Up, false, false) => {
                let count = self.take_count();
                cmds.push(Command::Select(SelectionTransform::MoveLine {
                    dir: Direction::Backward,
                    count,
                    behavior,
                }));
            }
            (KeyCode::Home, false, false) => {
                self.clear_prefixes();
                cmds.push(Command::Select(SelectionTransform::GotoLineStart {
                    behavior,
                }));
            }
            (KeyCode::End, false, false) => {
                self.clear_prefixes();
                cmds.push(Command::Select(SelectionTransform::GotoLineEnd {
                    behavior,
                }));
            }
            (KeyCode::PageUp, false, false) | (KeyCode::Char('b'), false, true) => {
                let count = self.take_count().saturating_mul(20);
                self.register = None;
                cmds.push(Command::Select(SelectionTransform::MoveLine {
                    dir: Direction::Backward,
                    count,
                    behavior,
                }));
            }
            (KeyCode::PageDown, false, false) | (KeyCode::Char('f'), false, true) => {
                let count = self.take_count().saturating_mul(20);
                self.register = None;
                cmds.push(Command::Select(SelectionTransform::MoveLine {
                    dir: Direction::Forward,
                    count,
                    behavior,
                }));
            }
            (KeyCode::Char('u'), false, true) => {
                let count = self.take_count().saturating_mul(10);
                self.register = None;
                cmds.push(Command::Select(SelectionTransform::MoveLine {
                    dir: Direction::Backward,
                    count,
                    behavior,
                }));
            }
            (KeyCode::Char('d'), false, true) => {
                let count = self.take_count().saturating_mul(10);
                self.register = None;
                cmds.push(Command::Select(SelectionTransform::MoveLine {
                    dir: Direction::Forward,
                    count,
                    behavior,
                }));
            }
            (KeyCode::Char('n'), false, false) => {
                let count = self.take_count();
                self.register = None;
                cmds.push(Command::Select(SelectionTransform::SearchNext {
                    dir: Direction::Forward,
                    count,
                    behavior,
                }));
            }
            (KeyCode::Char('N'), false, false) => {
                let count = self.take_count();
                self.register = None;
                cmds.push(Command::Select(SelectionTransform::SearchNext {
                    dir: Direction::Backward,
                    count,
                    behavior,
                }));
            }

            // Word motions
            (KeyCode::Char('w'), false, false) => {
                let count = self.take_count();
                cmds.push(Command::Select(SelectionTransform::MoveWordStart {
                    dir: Direction::Forward,
                    kind: WordKind::Word,
                    count,
                    behavior,
                }));
            }
            (KeyCode::Char('W'), false, false) => {
                let count = self.take_count();
                cmds.push(Command::Select(SelectionTransform::MoveWordStart {
                    dir: Direction::Forward,
                    kind: WordKind::LongWord,
                    count,
                    behavior,
                }));
            }
            (KeyCode::Char('b'), false, false) => {
                let count = self.take_count();
                cmds.push(Command::Select(SelectionTransform::MoveWordStart {
                    dir: Direction::Backward,
                    kind: WordKind::Word,
                    count,
                    behavior,
                }));
            }
            (KeyCode::Char('B'), false, false) => {
                let count = self.take_count();
                cmds.push(Command::Select(SelectionTransform::MoveWordStart {
                    dir: Direction::Backward,
                    kind: WordKind::LongWord,
                    count,
                    behavior,
                }));
            }
            (KeyCode::Char('e'), false, false) => {
                let count = self.take_count();
                cmds.push(Command::Select(SelectionTransform::MoveWordEnd {
                    dir: Direction::Forward,
                    kind: WordKind::Word,
                    count,
                    behavior,
                }));
            }
            (KeyCode::Char('E'), false, false) => {
                let count = self.take_count();
                cmds.push(Command::Select(SelectionTransform::MoveWordEnd {
                    dir: Direction::Forward,
                    kind: WordKind::LongWord,
                    count,
                    behavior,
                }));
            }

            // Line & document selections
            (KeyCode::Char('x'), false, false) => {
                let count = self.take_count();
                cmds.push(Command::Select(SelectionTransform::SelectLine { count }));
            }
            (KeyCode::Char('%'), false, false) => {
                self.clear_prefixes();
                cmds.push(Command::Select(SelectionTransform::SelectAll));
            }
            (KeyCode::Char('G'), false, false) => {
                let line_1_based = self.count.take();
                cmds.push(Command::Select(SelectionTransform::GotoLine {
                    line_1_based,
                    behavior,
                }));
            }

            // Selection manipulation & multi-cursor
            (KeyCode::Char(';'), false, false) => {
                self.clear_prefixes();
                cmds.push(Command::Select(SelectionTransform::CollapseToCursor));
            }
            (KeyCode::Char(';'), true, false) => {
                self.clear_prefixes();
                cmds.push(Command::Select(SelectionTransform::FlipDirection));
            }
            (KeyCode::Char(','), false, false) => {
                self.clear_prefixes();
                cmds.push(Command::Select(SelectionTransform::KeepPrimaryOnly));
            }
            (KeyCode::Char('C'), false, false) => {
                let count = self.take_count();
                cmds.push(Command::Select(SelectionTransform::CopySelectionVertical {
                    dir: Direction::Forward,
                    count,
                }));
            }
            (KeyCode::Char('C'), true, false) => {
                let count = self.take_count();
                cmds.push(Command::Select(SelectionTransform::CopySelectionVertical {
                    dir: Direction::Backward,
                    count,
                }));
            }
            (KeyCode::Char('s'), true, false) => {
                self.clear_prefixes();
                cmds.push(Command::Select(
                    SelectionTransform::SplitSelectionOnNewlines,
                ));
            }
            (KeyCode::Char('o'), true, false) => {
                self.clear_prefixes();
                cmds.push(Command::Select(SelectionTransform::ExpandSyntax));
            }
            (KeyCode::Char('i'), true, false) => {
                self.clear_prefixes();
                cmds.push(Command::Select(SelectionTransform::ShrinkSyntax));
            }

            // Mode switching
            (KeyCode::Char('v'), false, false) => {
                self.clear_prefixes();
                self.mode = match self.mode {
                    Mode::Normal => Mode::Select,
                    Mode::Select => Mode::Normal,
                    Mode::Insert => Mode::Normal,
                };
                cmds.push(Command::SetMode(self.mode));
            }
            (KeyCode::Escape, false, false) => {
                self.clear_prefixes();
                if self.mode == Mode::Select {
                    self.mode = Mode::Normal;
                    cmds.push(Command::SetMode(Mode::Normal));
                } else {
                    cmds.push(Command::Select(SelectionTransform::CollapseToCursor));
                }
            }

            // Insert mode entry (open transaction first, switch to Insert mode before collapsing to a point)
            (KeyCode::Char('i'), false, false) => {
                self.clear_prefixes();
                self.mode = Mode::Insert;
                return smallvec![
                    Command::History(HistoryCommand::BeginTransaction),
                    Command::SetMode(Mode::Insert),
                    Command::Select(SelectionTransform::PlacePointAtStart),
                ];
            }
            (KeyCode::Char('a'), false, false) => {
                self.clear_prefixes();
                self.mode = Mode::Insert;
                return smallvec![
                    Command::History(HistoryCommand::BeginTransaction),
                    Command::SetMode(Mode::Insert),
                    Command::Select(SelectionTransform::PlacePointAtEnd),
                ];
            }
            (KeyCode::Char('I'), false, false) => {
                self.clear_prefixes();
                self.mode = Mode::Insert;
                return smallvec![
                    Command::History(HistoryCommand::BeginTransaction),
                    Command::Select(SelectionTransform::GotoFirstNonBlank {
                        behavior: MoveBehavior::Move,
                    }),
                    Command::SetMode(Mode::Insert),
                    Command::Select(SelectionTransform::PlacePointAtStart),
                ];
            }
            (KeyCode::Char('A'), false, false) => {
                self.clear_prefixes();
                self.mode = Mode::Insert;
                return smallvec![
                    Command::History(HistoryCommand::BeginTransaction),
                    Command::Select(SelectionTransform::GotoLineEnd {
                        behavior: MoveBehavior::Move,
                    }),
                    Command::SetMode(Mode::Insert),
                    Command::Select(SelectionTransform::PlacePointAtEnd),
                ];
            }
            (KeyCode::Char('o'), false, false) => {
                self.clear_prefixes();
                self.mode = Mode::Insert;
                return smallvec![
                    Command::History(HistoryCommand::BeginTransaction),
                    Command::SetMode(Mode::Insert),
                    Command::Edit(EditCommand::OpenLine {
                        direction: Direction::Forward,
                    }),
                ];
            }
            (KeyCode::Char('O'), false, false) => {
                self.clear_prefixes();
                self.mode = Mode::Insert;
                return smallvec![
                    Command::History(HistoryCommand::BeginTransaction),
                    Command::SetMode(Mode::Insert),
                    Command::Edit(EditCommand::OpenLine {
                        direction: Direction::Backward,
                    }),
                ];
            }
            (KeyCode::Char('c'), false, false) => {
                let reg = self.take_register();
                self.count = None;
                self.mode = Mode::Insert;
                return smallvec![
                    Command::History(HistoryCommand::BeginTransaction),
                    Command::SetMode(Mode::Insert),
                    Command::Edit(EditCommand::DeleteSelection {
                        register: Some(reg),
                    }),
                ];
            }
            (KeyCode::Char('c'), true, false) => {
                self.clear_prefixes();
                self.mode = Mode::Insert;
                return smallvec![
                    Command::History(HistoryCommand::BeginTransaction),
                    Command::SetMode(Mode::Insert),
                    Command::Edit(EditCommand::DeleteSelection { register: None }),
                ];
            }

            // Direct edits
            (KeyCode::Char('d'), false, false) => {
                let reg = self.take_register();
                self.count = None;
                cmds.push(Command::Edit(EditCommand::DeleteSelection {
                    register: Some(reg),
                }));
                if self.mode == Mode::Select {
                    self.mode = Mode::Normal;
                    cmds.push(Command::SetMode(Mode::Normal));
                }
            }
            (KeyCode::Char('d'), true, false) => {
                self.clear_prefixes();
                cmds.push(Command::Edit(EditCommand::DeleteSelection {
                    register: None,
                }));
                if self.mode == Mode::Select {
                    self.mode = Mode::Normal;
                    cmds.push(Command::SetMode(Mode::Normal));
                }
            }
            (KeyCode::Char('y'), false, false) => {
                let reg = self.take_register();
                self.count = None;
                cmds.push(Command::Edit(EditCommand::Yank { register: reg }));
                if self.mode == Mode::Select {
                    self.mode = Mode::Normal;
                    cmds.push(Command::SetMode(Mode::Normal));
                }
            }
            (KeyCode::Char('p'), false, false) => {
                let count = self.take_count();
                let reg = self.take_register();
                cmds.push(Command::Edit(EditCommand::Paste {
                    direction: Direction::Forward,
                    register: reg,
                    count,
                }));
            }
            (KeyCode::Char('P'), false, false) => {
                let count = self.take_count();
                let reg = self.take_register();
                cmds.push(Command::Edit(EditCommand::Paste {
                    direction: Direction::Backward,
                    register: reg,
                    count,
                }));
            }
            (KeyCode::Char('>'), false, false) => {
                let count = self.take_count();
                cmds.push(Command::Edit(EditCommand::Indent { count }));
            }
            (KeyCode::Char('<'), false, false) => {
                let count = self.take_count();
                cmds.push(Command::Edit(EditCommand::Outdent { count }));
            }
            (KeyCode::Char('J'), false, false) => {
                self.clear_prefixes();
                cmds.push(Command::Edit(EditCommand::JoinLines));
            }
            (KeyCode::Char('~'), false, false) => {
                self.clear_prefixes();
                cmds.push(Command::Edit(EditCommand::SwitchCase {
                    mode: CaseMode::Toggle,
                }));
            }
            (KeyCode::Char('`'), false, false) => {
                self.clear_prefixes();
                cmds.push(Command::Edit(EditCommand::SwitchCase {
                    mode: CaseMode::Lower,
                }));
            }
            (KeyCode::Char('`'), true, false) => {
                self.clear_prefixes();
                cmds.push(Command::Edit(EditCommand::SwitchCase {
                    mode: CaseMode::Upper,
                }));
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
            (KeyCode::Char('U'), false, false) => {
                let count = self.take_count();
                self.register = None;
                cmds.push(Command::History(HistoryCommand::Redo {
                    actor: Actor::Human,
                    count,
                }));
            }

            _ => {
                self.clear_prefixes();
            }
        }

        cmds
    }
}
