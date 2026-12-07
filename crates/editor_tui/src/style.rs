//! Semantic cell styles, cursor shapes, and ANSI-inheriting theme tokens.

use editor_protocol::{SpanKind, ThemeWireSpec, WireCellStyle, WireColor};

/// Terminal color representation supporting ANSI palette indices and 24-bit RGB.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq, Hash)]
pub enum Color {
    #[default]
    Default,
    Ansi(u8),
    Ansi256(u8),
    Rgb(u8, u8, u8),
}

impl From<WireColor> for Color {
    fn from(value: WireColor) -> Self {
        match value {
            WireColor::Default => Self::Default,
            WireColor::Ansi(n) => Self::Ansi(n),
            WireColor::Ansi256(n) => Self::Ansi256(n),
            WireColor::Rgb(r, g, b) => Self::Rgb(r, g, b),
        }
    }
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
    pub const fn without(self, other: Self) -> Self {
        Self(self.0 & !other.0)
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

    pub fn apply_wire(mut self, wire: &WireCellStyle) -> Self {
        if let Some(fg) = wire.fg {
            self.fg = Color::from(fg);
        }
        if let Some(bg) = wire.bg {
            self.bg = Color::from(bg);
        }
        for (flag, opt) in [
            (CellAttrs::BOLD, wire.bold),
            (CellAttrs::DIM, wire.dim),
            (CellAttrs::ITALIC, wire.italic),
            (CellAttrs::UNDERLINE, wire.underline),
            (CellAttrs::REVERSE, wire.reverse),
        ] {
            match opt {
                Some(true) => self.attrs = self.attrs.union(flag),
                Some(false) => self.attrs = self.attrs.without(flag),
                None => {}
            }
        }
        self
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
    pub statusline: CellStyle,
    pub statusline_normal: CellStyle,
    pub statusline_select: CellStyle,
    pub statusline_insert: CellStyle,
    pub statusline_error: CellStyle,
    pub keyword: CellStyle,
    pub function: CellStyle,
    pub type_name: CellStyle,
    pub string: CellStyle,
    pub number: CellStyle,
    pub comment: CellStyle,
    pub constant: CellStyle,
    pub operator: CellStyle,
    pub variable: CellStyle,
    pub property: CellStyle,
    pub attribute: CellStyle,
    pub punctuation: CellStyle,
    pub diagnostic_error: CellStyle,
    pub diagnostic_warning: CellStyle,
    pub diagnostic_info: CellStyle,
    pub diagnostic_hint: CellStyle,
    pub picker: CellStyle,
    pub picker_border: CellStyle,
    pub picker_selected: CellStyle,
    pub picker_detail: CellStyle,
    pub popup: CellStyle,
    pub indicator_busy: CellStyle,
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
            statusline: CellStyle::new(Color::Ansi(15), Color::Ansi(8), CellAttrs::NONE),
            statusline_normal: CellStyle::new(Color::Ansi(0), Color::Ansi(4), CellAttrs::BOLD),
            statusline_select: CellStyle::new(Color::Ansi(0), Color::Ansi(5), CellAttrs::BOLD),
            statusline_insert: CellStyle::new(Color::Ansi(0), Color::Ansi(2), CellAttrs::BOLD),
            statusline_error: CellStyle::new(Color::Ansi(15), Color::Ansi(1), CellAttrs::BOLD),
            keyword: CellStyle::new(Color::Ansi(5), Color::Default, CellAttrs::NONE),
            function: CellStyle::new(Color::Ansi(4), Color::Default, CellAttrs::NONE),
            type_name: CellStyle::new(Color::Ansi(3), Color::Default, CellAttrs::NONE),
            string: CellStyle::new(Color::Ansi(2), Color::Default, CellAttrs::NONE),
            number: CellStyle::new(Color::Ansi(6), Color::Default, CellAttrs::NONE),
            comment: CellStyle::new(Color::Ansi(8), Color::Default, CellAttrs::ITALIC),
            constant: CellStyle::new(Color::Ansi(6), Color::Default, CellAttrs::NONE),
            operator: CellStyle::default(),
            variable: CellStyle::default(),
            property: CellStyle::new(Color::Ansi(6), Color::Default, CellAttrs::NONE),
            attribute: CellStyle::new(Color::Ansi(3), Color::Default, CellAttrs::NONE),
            punctuation: CellStyle::default(),
            diagnostic_error: CellStyle::new(Color::Ansi(1), Color::Default, CellAttrs::UNDERLINE),
            diagnostic_warning: CellStyle::new(
                Color::Ansi(3),
                Color::Default,
                CellAttrs::UNDERLINE,
            ),
            diagnostic_info: CellStyle::new(Color::Ansi(4), Color::Default, CellAttrs::UNDERLINE),
            diagnostic_hint: CellStyle::new(Color::Ansi(6), Color::Default, CellAttrs::UNDERLINE),
            picker: CellStyle::new(Color::Default, Color::Ansi(0), CellAttrs::NONE),
            picker_border: CellStyle::new(Color::Ansi(8), Color::Ansi(0), CellAttrs::NONE),
            picker_selected: CellStyle::new(Color::Default, Color::Ansi(4), CellAttrs::BOLD),
            picker_detail: CellStyle::new(Color::Ansi(8), Color::Ansi(0), CellAttrs::NONE),
            popup: CellStyle::new(Color::Default, Color::Ansi(0), CellAttrs::NONE),
            indicator_busy: CellStyle::new(Color::Ansi(3), Color::Ansi(8), CellAttrs::NONE),
        }
    }
}

impl Theme {
    /// Builds a [`Theme`] by overlaying wire overrides onto [`Theme::default()`].
    pub fn from_wire(spec: &ThemeWireSpec) -> Self {
        let mut theme = Self::default();
        let apply = |dst: &mut CellStyle, opt: &Option<WireCellStyle>| {
            if let Some(w) = opt {
                *dst = dst.apply_wire(w);
            }
        };
        apply(&mut theme.text, &spec.text);
        apply(&mut theme.gutter, &spec.gutter);
        apply(&mut theme.gutter_active, &spec.gutter_active);
        apply(&mut theme.eof_tilde, &spec.eof_tilde);
        apply(&mut theme.selection_primary, &spec.selection_primary);
        apply(&mut theme.selection_secondary, &spec.selection_secondary);
        apply(&mut theme.cursor_secondary, &spec.cursor_secondary);
        apply(&mut theme.statusline, &spec.statusline);
        apply(&mut theme.statusline_normal, &spec.statusline_normal);
        apply(&mut theme.statusline_select, &spec.statusline_select);
        apply(&mut theme.statusline_insert, &spec.statusline_insert);
        apply(&mut theme.statusline_error, &spec.statusline_error);
        apply(&mut theme.keyword, &spec.keyword);
        apply(&mut theme.function, &spec.function);
        apply(&mut theme.type_name, &spec.type_name);
        apply(&mut theme.string, &spec.string);
        apply(&mut theme.number, &spec.number);
        apply(&mut theme.comment, &spec.comment);
        apply(&mut theme.constant, &spec.constant);
        apply(&mut theme.operator, &spec.operator);
        apply(&mut theme.variable, &spec.variable);
        apply(&mut theme.property, &spec.property);
        apply(&mut theme.attribute, &spec.attribute);
        apply(&mut theme.punctuation, &spec.punctuation);
        theme
    }

    /// The style a diagnostic of `severity` lays over a cell: its color and an underline,
    /// keeping the cell's background.
    pub fn diagnostic(&self, severity: editor_protocol::Severity) -> CellStyle {
        match severity {
            editor_protocol::Severity::Error => self.diagnostic_error,
            editor_protocol::Severity::Warning => self.diagnostic_warning,
            editor_protocol::Severity::Info => self.diagnostic_info,
            editor_protocol::Severity::Hint => self.diagnostic_hint,
        }
    }

    /// Resolves the cell style for `kind`, respecting the `syntax_colors` toggle.
    pub fn style_for_span(&self, kind: SpanKind, syntax_colors: bool) -> Option<CellStyle> {
        if !syntax_colors {
            return None;
        }
        Some(match kind {
            SpanKind::Keyword => self.keyword,
            SpanKind::Function => self.function,
            SpanKind::Type => self.type_name,
            SpanKind::String => self.string,
            SpanKind::Number => self.number,
            SpanKind::Comment => self.comment,
            SpanKind::Constant => self.constant,
            SpanKind::Operator => self.operator,
            SpanKind::Variable => self.variable,
            SpanKind::Property => self.property,
            SpanKind::Attribute => self.attribute,
            SpanKind::Punctuation => self.punctuation,
        })
    }
}
