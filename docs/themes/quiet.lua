-- Quiet: filled surfaces in the terminal's own ANSI colors, written out. Every theme key
-- is here with the quiet preset's value, so this file is a template: change the palette to
-- recolor everything that uses a name, or change any one style. Keys you delete keep these
-- defaults.
--
-- The defaults only name the terminal's 16 ANSI colors, so Quiet follows whatever color
-- scheme the terminal has. Swap the palette for "#rrggbb" values to pin the colors down.
return {
    theme = {
        preset = "quiet",
        syntax_colors = true,
        -- Show a line's diagnostic message after its text.
        diagnostic_text = true,

        palette = {
            muted = "bright_black", -- line numbers, paths, details, borders
            surface = "black", -- statusline, cursorline and floating boxes
            raised = "bright_black", -- the selected row of a list
            bar_text = "white", -- text on the statusline
            accent = "blue", -- prompts, matches, normal mode
            error = "red",
            warning = "yellow",
            info = "blue",
            hint = "cyan",
        },

        -- The editor.
        text = "default",
        gutter = "muted",
        gutter_active = { bold = true },
        cell_selected = { fg = "magenta", bold = true }, -- the frame of the cells `CELL` acts on
        eof_tilde = "muted",
        cursorline = { bg = "surface" },
        selection_primary = { bg = "blue" },
        selection_secondary = { bg = "bright_black" },
        cursor_secondary = { reverse = true },

        -- The statusline. Its parts are laid over `statusline`: a part's color left
        -- unset (or "default") shows the statusline's.
        statusline = { fg = "bar_text", bg = "surface" },
        statusline_normal = { fg = "black", bg = "accent", bold = true },
        statusline_select = { fg = "black", bg = "magenta", bold = true },
        statusline_insert = { fg = "black", bg = "green", bold = true },
        statusline_error = { fg = "error", bold = true },
        statusline_path = "muted", -- the file's directory
        statusline_title = { bold = true }, -- the file's name
        statusline_dirty = "yellow", -- the ● after an unsaved file
        statusline_info = "muted", -- [RO], selection count, plain indicators
        statusline_position = {},
        prompt = { fg = "accent", bold = true }, -- `:`, `/`, `select:` and the picker's ›
        indicator_busy = "yellow",
        indicator_error = "error",

        -- Diagnostics: the marks under the text, and the message after the line.
        diagnostic_error = { fg = "error", underline = true },
        diagnostic_warning = { fg = "warning", underline = true },
        diagnostic_info = { fg = "info", underline = true },
        diagnostic_hint = { fg = "hint", underline = true },
        diagnostic_text_error = { fg = "error", italic = true },
        diagnostic_text_warning = { fg = "warning", italic = true },
        diagnostic_text_info = { fg = "info", italic = true },
        diagnostic_text_hint = { fg = "hint", italic = true },

        -- Pickers and the `:` completion list. The parts are laid over `picker`.
        picker = { bg = "surface" },
        picker_border = "muted",
        picker_title = { bold = true },
        picker_selected = { bg = "raised", bold = true },
        picker_match = { fg = "accent", bold = true },
        picker_dir = "muted",
        picker_detail = "muted",

        -- Hover and other popups.
        popup = { bg = "surface" },
        popup_border = "muted",

        -- The tab strip and the path row under it.
        tab_bar = { fg = "bar_text", bg = "surface" },
        tab_active = { fg = "black", bg = "bar_text", bold = true },
        tab_inactive = "muted",
        breadcrumb = "muted",

        -- Syntax.
        keyword = "magenta",
        ["function"] = "blue",
        type_name = "yellow",
        string = "green",
        number = "cyan",
        comment = { fg = "muted", italic = true },
        constant = "cyan",
        operator = "default",
        variable = "default",
        property = "cyan",
        attribute = "yellow",
        punctuation = "default",
    },
}
