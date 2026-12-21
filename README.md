# Wi-Fi Switcher (MacMod's tool)

A tool for [MacMod's](https://github.com/Tcord360/MacMods) that picks your Wi-Fi for you.

- Keep a list of networks, best first.
- **Always switch to it**: joined as soon as it's in range, even when you're on another network (your home Wi-Fi).
- **Only when offline**: joined only when the Mac has lost Wi-Fi (your phone's hotspot), and left again as soon as an "always" network shows up.

It checks again whenever the Wi-Fi connection changes, after the Mac wakes, every 10 seconds while offline and every minute while on a network that isn't the best one.

## Setup

1. In MacMod's Settings, open **Wi-Fi Switcher**.
2. Allow Location Services when asked. macOS only tells apps the names of Wi-Fi networks if they may use Location Services.
3. Add your home Wi-Fi as *Always switch to it* and your hotspot as *Only when offline*.
4. Optional: type a network's password. Without one, MacMod's lets macOS use the password it already remembers for that network.

## Building

`macmod/build_module.sh` builds `build/macmod/WifiSwitcher.macmod.zip` and `module.json`. On every push to `main`, GitHub Actions builds it and publishes both to the `macmod` release, where MacMod's picks it up.
