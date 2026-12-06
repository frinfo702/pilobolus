//! Core command algebra separating keymap dialects from the editing engine.
//!
//! All dialects compile key sequences down to [`Command`] values consisting of
//! selection transformations ([`SelectionTransform`]), buffer edits ([`EditCommand`]),
//! history actions ([`HistoryCommand`]), and mode transitions ([`Command::SetMode`]).

use rope::Rope;
use std::ops::Range;

/// Distinguishes editing actors on the shared CRDT buffer.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub enum Actor {
    Human,
    External,
}

/// Modal editing state of the document/dialect.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Hash)]
pub enum Mode {
    #[default]
    Normal,
    Select,
    Insert,
}

/// Directional orientation for motions, searches, and pastes.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub enum Direction {
    Forward,
    Backward,
}

/// Whether a motion moves the selection or extends the existing selection.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub enum MoveBehavior {
    Move,
    Extend,
}

/// Word classification used by `w`/`e`/`b` vs `W`/`E`/`B`.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub enum WordKind {
    Word,
    LongWord,
}

/// Inner (`i`) vs around (`a`) modifier for text objects.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub enum TextObjectScope {
    Inside,
    Around,
}

/// Case conversion mode.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub enum CaseMode {
    Toggle,
    Lower,
    Upper,
}

/// First-class syntax node categories in the command algebra.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub enum SyntaxNodeKind {
    Function,
    Parameter,
    Block,
    Type,
    Statement,
    Comment,
}

/// Text objects resolvable on a buffer.
#[derive(Clone, Copy, Debug, Eq, PartialEq, Hash)]
pub enum TextObject {
    Word(WordKind),
    SurroundingPair(char, char),
    Paragraph,
    Syntax(SyntaxNodeKind),
}

/// Trait implemented by syntax providers (e.g. Tree-sitter in Phase 2, or test doubles in Phase 0)
/// to supply AST node spans for first-class syntax selection commands.
pub trait SyntaxProvider: Send + Sync {
    /// Returns the byte range for a syntax text object at `byte_offset`.
    fn syntax_object_range(
        &self,
        rope: &Rope,
        byte_offset: usize,
        kind: SyntaxNodeKind,
        scope: TextObjectScope,
    ) -> Option<Range<usize>>;

    /// Expands `range` to the smallest enclosing syntax node strictly larger than `range`.
    fn expand_syntax_selection(&self, rope: &Rope, range: Range<usize>) -> Option<Range<usize>>;

    /// Shrinks `range` to a child syntax node strictly smaller than `range`.
    fn shrink_syntax_selection(&self, rope: &Rope, range: Range<usize>) -> Option<Range<usize>>;
}

/// Transformations applied to the active [`crate::selection::SelectionSet`].
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum SelectionTransform {
    MoveGrapheme {
        dir: Direction,
        count: u32,
        behavior: MoveBehavior,
    },
    MoveLine {
        dir: Direction,
        count: u32,
        behavior: MoveBehavior,
    },
    MoveWordStart {
        dir: Direction,
        kind: WordKind,
        count: u32,
        behavior: MoveBehavior,
    },
    MoveWordEnd {
        dir: Direction,
        kind: WordKind,
        count: u32,
        behavior: MoveBehavior,
    },
    GotoLineStart {
        behavior: MoveBehavior,
    },
    GotoFirstNonBlank {
        behavior: MoveBehavior,
    },
    GotoLineEnd {
        behavior: MoveBehavior,
    },
    GotoLine {
        line_1_based: Option<u32>,
        behavior: MoveBehavior,
    },
    GotoDocumentEnd {
        behavior: MoveBehavior,
    },
    FindChar {
        ch: char,
        dir: Direction,
        inclusive: bool,
        count: u32,
        behavior: MoveBehavior,
    },
    GotoMatchingBracket {
        behavior: MoveBehavior,
    },
    /// Helix `x`: select whole lines, extending by `count` lines if already line-wise.
    SelectLine {
        count: u32,
    },
    SelectAll,
    TextObject {
        object: TextObject,
        scope: TextObjectScope,
    },
    ExpandSyntax,
    ShrinkSyntax,
    CollapseToCursor,
    PlacePointAtStart,
    PlacePointAtEnd,
    FlipDirection,
    KeepPrimaryOnly,
    CopySelectionVertical {
        dir: Direction,
        count: u32,
    },
    SplitSelectionOnNewlines,
}

/// Edits applied across every range in the active [`crate::selection::SelectionSet`].
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum EditCommand {
    InsertText(String),
    InsertNewline,
    DeleteBackward {
        count: u32,
    },
    DeleteForward {
        count: u32,
    },
    DeleteSelection {
        register: Option<char>,
    },
    ReplaceWithChar(char),
    Yank {
        register: char,
    },
    Paste {
        direction: Direction,
        register: char,
        count: u32,
    },
    OpenLine {
        direction: Direction,
    },
    Indent {
        count: u32,
    },
    Outdent {
        count: u32,
    },
    JoinLines,
    SwitchCase {
        mode: CaseMode,
    },
}

/// Transaction grouping and actor-isolated CRDT Undo/Redo commands.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum HistoryCommand {
    BeginTransaction,
    CommitTransaction,
    Undo { actor: Actor, count: u32 },
    Redo { actor: Actor, count: u32 },
}

/// Common command algebra emitted by keymap dialects and executed by [`crate::document::Document`].
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum Command {
    Select(SelectionTransform),
    Edit(EditCommand),
    History(HistoryCommand),
    SetMode(Mode),
}
