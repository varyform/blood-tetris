# Blood Tetris

[![BloodPkg](https://bloodpkg.org/badge/varyform/blood-tetris.svg)](https://bloodpkg.org/pkg/varyform/blood-tetris/)

Tetris for macOS, written in [Blood](https://github.com/anomalyco/blood). It draws on the GPU with Metal and computes every sound itself: there are no image or audio files.

![Clearing four rows at once](docs/play.jpg)

- **Rules:** SRS rotation with wall kicks, 7-piece bag, hold, ghost piece, five next pieces, lock delay, T-spins, back-to-back, combos and perfect clears. The best score is saved.
- **Graphics:** bevelled glass blocks over a procedural nebula, HDR bloom, particles, light beams and shock waves that bend the picture. On an HDR display the highlights go brighter than white.
- **Sound:** 19 synthesized effects and a synthwave arrangement of the Russian folk song "Korobeiniki" that follows the game.

![The title screen](docs/title.jpg)

## Build and run

You need a Mac with Apple silicon, macOS 15 or newer, Xcode Command Line Tools with Clang 19 or newer, and Blood 0.0.25. To install Blood:

```sh
curl -fsSLO https://github.com/anomalyco/blood/raw/HEAD/tools/install/install.sh && sh install.sh
export PATH="$HOME/.blood/bin:$PATH"
```

Then:

```sh
git clone https://github.com/varyform/blood-tetris && cd blood-tetris
blood build tetris.main -o tetris
./tetris
```

Blood is pre-alpha and changes often, so other versions may not build this.

## Keys

| Key | Action |
|---|---|
| ← → | move |
| ↓ | fall faster |
| Space | drop |
| ↑ or X | turn right |
| Z | turn left |
| A | turn around |
| C or Shift | hold |
| Esc or P | pause |
| M / N | sound / music on or off |
| F | full screen |
| H | HDR on or off |

## Code

| File | Contents |
|---|---|
| `game.blood` | the rules, with no clock, drawing or sound |
| `synth.blood`, `music.blood` | oscillators, filters, effects and the soundtrack |
| `fx.blood` | particles, waves, shake and springs |
| `canvas.blood`, `draw.blood` | the shapes and shader uniforms of a frame |
| `app.blood`, `main.blood` | menus, keys and the main loop |
| `lab.blood`, `shots.blood` | the self-test, and the bot that takes the screenshots |
| `host/` | Objective-C window, Metal passes and audio mixer, and the shaders |

## Test

```sh
blood test
./tetris --self-test
```

The self-test runs the real renderer and mixer without a window or a speaker and checks the colours and levels that come out.

`./tetris --screenshot DIR` renders the two pictures above as PNG files.

## License

[MIT](LICENSE)
