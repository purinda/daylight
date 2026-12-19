# Daylight mockups

Open [Computers](index.html) locally. Select Studio, adjust Picture, then
Connect. The controls below the window switch between examples. They belong
to the prototype. All samples reset on reload. No system clipboard, files,
network or device permissions are used.

| Entry | What to try |
| --- | --- |
| [Computers](index.html) | Discover or add a sample computer. Pair with Orchid, or edit Studio’s picture and connect. |
| [Desktop](session-controls/index.html) | [Control guide](session-controls/README.md) for the pull-down bar, example clipboard and keyboard profiles. |
| [Debug](debug.html) | Example timing trace and simulated benchmark. The ordinary prototype never loads debug.js. |

## Shared implementation

The picker follows [ComputerPicker](../../Sources/Daylight/ComputerPicker.swift).
The single [desktop](session.js) follows [SessionControlBar](../../Sources/Daylight/SessionControlBar.swift),
[StreamControls](../../Sources/Daylight/StreamControls.swift) and
[ClipboardControls](../../Sources/Daylight/ClipboardControls.swift).
[Components](components.js) supplies icons, fields, rows, menus, sheets and the
sharpening slider. [Appearance](daylight.css) supplies light and dark system
colours, type and opaque surfaces. These are HTML equivalents of the native
views. The Mac app does not load these files.

## Verification

With Xcode selected, run `swift Scripts/mockups.swift check` from the project
root for the offscreen WebKit interactions. Run `swift Scripts/mockups.swift`
to also regenerate the saved renders. Pass a scene name such as `desktop`
to regenerate just one. Only the review controls and transitions are
suppressed during rendering.

[Picker](01-hosts.png) · [Desktop](02-desktop.png) ·
[Statistics](03-statistics.png) · [Debug statistics](04-debug-statistics.png)

## Wallpaper

The [Alpine Dawn illustration](alpine-dawn.png) was generated with the
built-in imagegen tool. The original PNG is used across the prototypes.

> Create a single original wallpaper illustration in a very wide 16:9 landscape
> format, 2560 × 1440 or higher. A serene luminous alpine lake just as the sun
> rises, an exceptionally beautiful mid-century travel art print meets a
> contemporary finely textured editorial landscape painting. A perfect softly
> glowing pale gold sun disk centred at 74% across and 34% down from the top,
> above distant hazy serrated mountain peaks, reflected as broken bands of warm
> light in the lake below. Delicate sweeping bands of peach and coral clouds in
> a luminous pale apricot and soft rose sky grading into faint cool mist-blue at
> the top. Layer after layer of angular mountain ridges fading in atmospheric
> haze, sunlit warm flanks, deep teal-blue shadows and cool blue distant peaks.
> Strong sweeping diagonals of dark forested ridges frame the lake. Individual
> elegant pine silhouettes, a taller cluster along the far left edge, smaller
> dark pines on the far right. Quiet expanse of rippled turquoise and inky blue
> water across the lower third and tiny tree-covered headlands. Rich petrol,
> deep ink navy, mineral teal, salmon and warm apricot. Intricate organic
> gouache detail inside large confident shapes, subtle tactile screenprinted
> grain, soft distant light, strong graphic contours and an elegant calm
> composition. Premium desktop wallpaper, full bleed to every edge. No
> interface, text, letters, logos, signatures, frames or borders. No people,
> boats, buildings, animals, roads or vehicles. No photography, 3D render,
> mockup or flat vector
> gradients.
