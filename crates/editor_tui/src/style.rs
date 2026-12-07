//! Semantic cell styles, cursor shapes, and ANSI-inheriting theme tokens.

/// Terminal color representation supporting ANSI palette indices and 24-bit RGB.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Hash)]
pub enum Color {
    #[default]
    Default,
    Ansi(u8),
    Ansi256(u8),
    Rgb(u8, u8, u8),
}

/// Bitflags for cell text attributes.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Hash)]
pub struct CellAttrs(u8);

impl CellAttrs {
    pub const NONE: Self = Self(0);
    pub const BOLD: Self = Self(1 << 0);
    pub const DIM: Self = Self(1 << 1);
    pub const ITALIC: Self = Self(1 << 2);
    pub const UNDERLINE: Self = Self(1 << 3);
    pub const REVERSE: Self = Self(1 << 4);

    #[inline]
    pub const fn empty() -> Self {
        Self::NONE
    }

    #[inline]
    pub const fn contains(self, other: Self) -> bool {
        (self.0 & other.0) == other.0
    }

    #[inline]
    pub const fn union(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }

    #[inline]
    pub const fn is_empty(self) -> bool {
        self.0 == 0
    }
}

impl std::ops::BitOr for CellAttrs {
    type Output = Self;

    fn bitor(self, rhs: Self) -> Self::Output {
        self.union(rhs)
    }
}

/// Complete visual style for a single terminal cell.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Hash)]
pub struct CellStyle {
    pub fg: Color,
    pub bg: Color,
    pub attrs: CellAttrs,
}

impl CellStyle {
    pub const fn new(fg: Color, bg: Color, attrs: CellAttrs) -> Self {
        Self { fg, bg, attrs }
    }
}

/// Terminal hardware cursor shape (`DECSCUSR`).
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Hash)]
pub enum CursorShape {
    #[default]
    Block,
    Bar,
    Underline,
}

/// Semantic theme tokens inheriting the host terminal's ANSI palette.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Theme {
    pub text: CellStyle,
    pub gutter: CellStyle,
    pub gutter_active: CellStyle,
    pub eof_tilde: CellStyle,
    pub selection_primary: CellStyle,
    pub selection_secondary: CellStyle,
    pub cursor_secondary: CellStyle,
    pub external_edit: CellStyle,
    pub statusline: CellStyle,
    pub statusline_normal: CellStyle,
    pub statusline_select: CellStyle,
    pub statusline_insert: CellStyle,
    pub statusline_error: CellStyle,
}

impl Default for Theme {
    fn default() -> Self {
        Self {
            text: CellStyle::default(),
            gutter: CellStyle::new(Color::Ansi(8), Color::Default, CellAttrs::NONE),
            gutter_active: CellStyle::new(Color::Ansi(7), Color::Default, CellAttrs::BOLD),
            eof_tilde: CellStyle::new(Color::Ansi(8), Color::Default, CellAttrs::NONE),
            selection_primary: CellStyle::new(Color::Default, Color::Ansi(4), CellAttrs::NONE),
            selection_secondary: CellStyle::new(Color::Default, Color::Ansi(8), CellAttrs::NONE),
            cursor_secondary: CellStyle::new(Color::Default, Color::Default, CellAttrs::REVERSE),
            external_edit: CellStyle::new(Color::Ansi(3), Color::Ansi(8), CellAttrs::NONE),
            statusline: CellStyle::new(Color::Ansi(15), Color::Ansi(8), CellAttrs::NONE),
            statusline_normal: CellStyle::new(Color::Ansi(0), Color::Ansi(4), CellAttrs::BOLD),
            statusline_select: CellStyle::new(Color::Ansi(0), Color::Ansi(5), CellAttrs::BOLD),
            statusline_insert: CellStyle::new(Color::Ansi(0), Color::Ansi(2), CellAttrs::BOLD),
            statusline_error: CellStyle::new(Color::Ansi(15), Color::Ansi(1), CellAttrs::BOLD),
        }
    }
}
