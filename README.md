# unity-roslyn.nvim

**Use a newly saved C# script in another file without switching back to Unity.**

Unity-generated C# projects may explicitly list source files. If you create a script in Neovim, Roslyn can miss it until Unity refreshes and regenerates the project. This plugin gives Roslyn a local MSBuild overlay that discovers scripts under `Assets/` and puts them in the appropriate Unity assembly. It does not compile the game or modify Unity's project files.

## Install in LazyVim

- Neovim **0.12+**, a .NET SDK, and a Roslyn language server compatible with [roslyn.nvim](https://github.com/seblyng/roslyn.nvim#-requirements).
- If you use Mason, install the server with `:MasonInstall roslyn-language-server`; see [roslyn.nvim's installation guide](https://github.com/seblyng/roslyn.nvim#-installation) if you need a newer build.
- Generate C# project files for your Unity project at least once. You need a `.sln` or `.slnx` and the generated `.csproj` files beside `Assets/` and `ProjectSettings/`. In Unity, look under **Preferences → External Tools** for **Regenerate project files**; the button is provided by supported external editor integrations. You do not have to use that editor for day-to-day work.

Save this as `~/.config/nvim/lua/plugins/unity-roslyn.lua`:

```lua
return {
  "neovim/nvim-lspconfig",
  dependencies = {
    {
      "connorwally/unity-roslyn.nvim",
      dependencies = { { "seblyng/roslyn.nvim", opts = {} } },
    },
  },
  opts = {
    servers = { roslyn = { mason = false } },
    setup = {
      roslyn = function(server, opts)
        vim.lsp.config(server, opts)
        require("unity-roslyn").setup()
        return true
      end,
    },
  },
}
```

If you already configure Roslyn in LazyVim, add the dependency and use the `setup.roslyn` hook in your existing config. If the LazyVim .NET extra starts OmniSharp too, disable it with `servers.omnisharp = { enabled = false }` to avoid duplicate C# clients.

## Try it

1. Open an existing Unity C# script and run `:UnityRoslynStatus` to check the detected project and solution.
2. Without switching to Unity, save a new `.cs` file in the same assembly and reference its type from the original script.
3. Press `gd` on the type. Roslyn should jump to the new file once it detects the save.

There is no Unity package, launcher, or terminal integration to install. Non-Unity workspaces keep their normal Roslyn launch settings; Unity uses a dedicated server process so its MSBuild settings don't leak through Roslyn's shared daemon.

## Scope and troubleshooting

- The overlay follows `.asmdef` and `.asmref` boundaries within `Assets/`, including nested assemblies. Scripts outside those boundaries use Unity's predefined runtime, Editor, and legacy first-pass assemblies. A type still has to be accessible under Unity's normal reference rules.
- The plugin works with **existing, generated projects**. After adding an assembly, changing references or platforms, or switching branches with stale project files, regenerate them in Unity and run `:UnityRoslynRefresh` from a Unity C# buffer. The plugin never launches Unity or writes to the `.csproj` or solution files.
- Ordinary saved `.cs` files are picked up through Roslyn's file watching. Saving an `.asmdef` or `.asmref` in Neovim refreshes the assembly map if it changed. After renaming, deleting, or editing those files outside Neovim, run `:UnityRoslynRefresh`.
- The overlay only adds source membership under `Assets/`. It does not discover new package sources or resolve `.asmref` targets in external packages.
- If a root has both `.sln` and `.slnx` for the same project, the plugin prefers `.slnx`. If you have multiple distinct solutions and none matches the Unity folder name, pass `setup({ select_solution = function(root, candidates) ... end })` and return one of the candidate paths, or remove the stale solution.
- For the overlay, Roslyn's `cmd` must be a stdio argument list, as it is in `roslyn.nvim` by default. If your configuration already sets `CustomAfterMicrosoftCommonTargets`, the plugin leaves it alone and reports the conflict in `:UnityRoslynStatus`.

The first release targets LazyVim + `roslyn.nvim`. The included smoke test was run on macOS; Linux and Windows have not yet been verified.

## Development

Run the integration smoke test with Neovim, the .NET SDK, and the Roslyn server available. It builds temporary project metadata, exercises real definition requests, and does not launch Unity:

```sh
ROSLYN_NVIM=/path/to/roslyn.nvim ROSLYN_SERVER=/path/to/roslyn-language-server \
  nvim --headless -u NONE -i NONE -l tests/smoke.lua
```

## License

[MIT](LICENSE).
