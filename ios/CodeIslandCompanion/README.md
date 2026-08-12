# CrewDeck Buddy

This is the Xcode project for the CrewDeck iPhone, Live Activity, and Apple Watch Buddy.

For the product overview, setup guide, protocol notes, and screenshots, see:

- [`../../apple-companion/README.md`](../../apple-companion/README.md)

## Project Contents

- `CrewDeckCompanion/` - iPhone app
- `CrewDeckCompanionWidget/` - iPhone Live Activity, Dynamic Island, and StandBy UI
- `CrewDeckWatchApp/` - Apple Watch app
- `CrewDeckWatchWidget/` - watchOS widget
- `Shared/` - shared models, display helpers, and mascot views
- `project.yml` - XcodeGen project definition

## Open in Xcode

```bash
cd ios/CrewDeckCompanion
xcodegen generate
open CrewDeckCompanion.xcodeproj
```
