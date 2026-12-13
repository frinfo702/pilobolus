-- Bare: Quiet's layout with nothing filled in. The statusline, the current line and the
-- floating boxes sit on the terminal's own background, the mode is colored text instead
-- of a pill, the selected row of a list is bold, and diagnostics keep their gutter color
-- and underline but show no message after the line.
--
-- The preset does all of that; the keys below are the ones it changes, so you can bring
-- any of them back.
return {
    theme = {
        preset = "bare",
        -- diagnostic_text = true,
        -- cursorline = { bg = "black" },
        -- statusline = { fg = "white", bg = "black" },
        -- statusline_normal = { fg = "black", bg = "blue", bold = true },
        -- picker = { bg = "black" },
        -- picker_selected = { bg = "bright_black", bold = true },
        -- popup = { bg = "black" },
    },
}
