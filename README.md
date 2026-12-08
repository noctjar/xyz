<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="mockups/logo/xyz-lockup-wordmark-indigo-dark.svg">
    <img src="mockups/logo/xyz-lockup-wordmark-indigo.svg" alt="XYZ: Examine your Zipbox." width="480">
  </picture>
</p>

XYZ is a Mac menu bar app for your [Zipbox](https://zipbox.ai) Boxes.

> **Not affiliated with Zipbox.** XYZ is an independent project. Zipbox.ai did not make it, does not support it and does not endorse it. "Zipbox" is used only to say which service XYZ works with.

## What it does

- Shows your Boxes, their state, tier and cost, and your credit.
- Pauses, resumes, restarts and deletes Boxes.
- Creates and forks Boxes.
- Sends files and folders to a Box, from XYZ or from Finder (right-click > Services > Send to a Box with XYZ).
- Runs one command on a Box and shows its output (Quick Exec).
- Opens a Box in ZipOS.

## Install

XYZ runs on Macs with Apple silicon and macOS 14 or later.

1. Download `XYZ.zip` from the [latest release](../../releases/latest).
2. Unzip it and move `XYZ.app` to your Applications folder.
3. Open Terminal and run this command:

   ```sh
   xattr -dr com.apple.quarantine /Applications/XYZ.app
   ```

4. Open XYZ. Its icon shows in the menu bar.

**Why step 3:** XYZ is not signed with an Apple Developer ID, so macOS blocks it the first time. The command removes the download flag that causes the block. It only changes `XYZ.app`.

Don't want to use the Terminal? Open XYZ once, then go to System Settings > Privacy & Security and click **Open Anyway**.

## Your API key

XYZ asks for an API key from Zipbox Settings. It checks the key with Zipbox, then saves it in your macOS Keychain. The key is not stored anywhere else.

macOS can ask: "XYZ wants to use your confidential information stored in your keychain." Type your Mac password and click **Always Allow**. This can happen again after you install a new version of XYZ.

To remove the key, click the gear button in XYZ, then click **Remove key**.

## Build from source

You need Xcode 16 or later and [mise](https://mise.jdx.dev).

```sh
mise install
mise run test      # run the tests
mise run dev       # build and open a Debug build
mise run release   # build build/Build/Products/Release/XYZ.app
```

## License

MIT. See [LICENSE](LICENSE).
