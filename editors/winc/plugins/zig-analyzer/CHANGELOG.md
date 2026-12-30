# Changelog

## 0.2.0

- Requires Winc 0.4.0 or later.
- The project root is the nearest folder with a `build.zig`, so a project in a subfolder of an opened repository loads without opening the subfolder.
- Winc offers to install a missing server with Homebrew through the server's own `install` entry; the **Install Server with Homebrew** command is gone.
- The settings page checks the server with `--version`.

## 0.1.0

- First release: starts the zig-analyzer language server for Zig and ZON files.
- On macOS and Linux, a missing server can be installed with Homebrew from the plugin page.
