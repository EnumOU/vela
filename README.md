<p align="center">
  <img src="assets/banner.svg" alt="Vela, a personal assistant for T3 Code" width="100%">
</p>

# Vela

Vela brings your [T3 Code](https://github.com/pingdotgg/t3code) workspace to iPhone, iPad and Apple Watch. Use a daily conversation for quick questions, start a separate thread for a longer task, or check a routine’s findings on the go.

- **Chat** opens on Daybook. The latest reply from Today appears above questions, running work and pinned conversations. Answer short choices directly in the feed, open Activity for longer questions and review approvals in T3 Code. Use the plus menu in Today’s composer to attach images or files and choose a model.
- **Voice** supports English and Estonian. Interrupt a spoken reply to ask a follow-up. The Watch sends audio through your paired iPhone.
- **Routines** run on your T3 Code server. Create a paused schedule, try one run, then decide when it should repeat.
- **Tasks** collects findings from [routine reports](docs/routine-tasks.md). Open a finding to prepare a new conversation and review the draft before sending it.

## Help and feedback

[Get help](https://enum.ee/support.html?app=vela) · [Send feedback privately](https://enum.ee/feedback.html?app=vela) · [Support our work](https://enum.ee/contribute.html)

You can also send feedback in Settings. Leave out passwords, recovery phrases and other sensitive information.

## Build and test

Use Xcode 26 or later with Swift 6. The app supports iOS and iPadOS 17 or later. The optional Apple Watch companion requires watchOS 10 or later.

1. Open `Vela.xcodeproj`. Select **Vela**, choose an iPhone or iPad simulator, and run the app. You can explore setup and run the offline tests without a server or API key.
2. Choose **Product → Test** with an iPhone simulator selected to run the controller tests. Use the **VelaWatch** scheme for the Watch simulator.
3. For a physical device, set the project’s **VELA_APP_ID** build setting to a unique bundle identifier and choose your team for both targets. The Watch identifier and companion link follow that setting.

Run the shared library tests on macOS 14 or later and build both apps from the command line.

```sh
swift test --package-path VelaCore
xcodebuild -project Vela.xcodeproj -scheme Vela \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Vela.xcodeproj -scheme VelaWatch \
  -destination 'generic/platform=watchOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

## Connect your server

Choose **Connect T3 Code** and enter your server’s Streamable HTTP MCP endpoint, such as `https://server.example.org/mcp`. Enter the title of your workspace. The default is **Assistant**. Choose **Save & Connect** and finish OAuth pairing. The advanced settings also support bearer tokens. Use **Settings → Setup Guide** to check a connection later.

T3 Code manages conversations, tools, permissions and schedules. New servers default to **Approval Required** for new threads. Existing threads keep their own mode. Task decisions and links stay on each device. Resetting Vela on a device does not stop schedules on the server.

Apple speech works without an OpenAI key. If you select OpenAI speech under **Settings → Voice & Speech**, enter your own key in the app. The phone sends audio or reply text to the configured speech service independently of T3 Code. Vela stores credentials in the Keychain.

## Explore the source

[VelaCore](VelaCore) contains the MCP client, OAuth flow, routine and task models, speech utilities and Watch protocol. [VelaApp](VelaApp) contains the iPhone and iPad interface, audio handling and Watch relay. [VelaWatchApp](VelaWatchApp) contains the watchOS companion. The [architecture guide](docs/architecture.md) describes how they exchange data.

## License

The code and documentation use the [MIT license](LICENSE). The icons, illustrations and banner have [separate artwork terms](ARTWORK.md).
