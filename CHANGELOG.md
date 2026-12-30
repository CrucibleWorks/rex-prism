# Changelog

## Unreleased

- Prepare Prism for Rex as a standalone project for pane and session colors, with macOS installation and an experimental manual FreeBSD profile. Existing action names and on-disk data formats are unchanged.
- Remember a pane's theme by session and tab name too, so tabs with one terminal pane keep their colors when a workspace is closed and reopened. Themes picked earlier are covered when the watcher starts. The store gains a `tabs/` folder; existing entries are unchanged, and older versions ignore it.
