# Daylight design preview

Open [index.html](index.html) in a desktop browser with the CSS, JavaScript
and wallpaper beside it. No server or installation is needed.

1. Select **Studio**, turn on **Shared Clipboard** and choose **Connect**.
2. In the toolbar's clipboard menu, try **Copy to Mac** and **Paste from Mac**.
   The latter replaces the selected line with a sample colour. You can also
   select another line and use ⌘C and ⌘V inside the preview.
3. Click **Statistics** or press **S** to see stream resolution, frame rate
   and network round trip. Press **Esc** to close the panel and again to
   return to the computers. Sharing resets on disconnect. Try **Atlas** to
   see an unavailable network reading.

This offline design study simulates the Mac window, Linux editor, clipboard
and performance data. It never connects to a host, accesses the system
clipboard, edits files or runs a benchmark. Reloading restores the examples.

## Developer preview

Open [debug.html](debug.html) to launch the same mock with the
`?debug=1` flag. Connect to Studio and press **S** for the detailed
[debug inspector](04-debug-statistics.png). **Run Benchmark** opens a
simulated test and sample result. The regular preview has no developer
controls and loads none of that JavaScript. The planned native app will
exclude these tools from release builds.

## Captures

[Saved computers](01-hosts.png), [active session](02-desktop.png) and
[session statistics](03-statistics.png) were rendered at 2× in macOS WebKit
from the regular preview. The debug capture uses the same window and scale.
The interface, sunrise icon and chart use HTML, CSS and SVG.
The Mac client design remains [Swift and AppKit](../architecture.md).

## Wallpaper prompt

The [Alpine Dawn illustration](alpine-dawn.png) was generated with the
built-in imagegen tool. The original PNG is used in both views.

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
