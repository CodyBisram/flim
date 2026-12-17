# The founding hundred is full

A contact sheet shot to the last frame: ten strips of ten 3:4 frames, numbered 1 to 100 in the
rebate, every one exposed (abstract warm exposures drawn from one seed: colour fields, light
leaks, flash falloff, grain, from blown-out day to night). The Founding 100 seal is stamped over it,
upright and a little off centre, in #A88C38 at full strength.

- **Post** 1080 x 1350: the sheet fills the top two thirds; the headline and the mono line sit under
  it, left-aligned to its edge, inside the central 1080 x 1080 so the profile grid's crop keeps them.
- **Story** 1080 x 1920: the same, centred.

The seal is the app's `SealArt` (`Flim/Views/DeskComponents.swift` on main, the port of the reel's
`seals/flim-seal.jsx`) redrawn in SVG with the same numbers: outer ring r46 at 1.6, inner ring r31
at 0.9, a 7% fill, "FOUNDING 100" in IBM Plex Mono 7 on an r36 arc, "100" in Libre Caslon Text 12.5,
"2026" in mono 6. A faint paper-coloured edge under its strokes keeps it readable over the frames.
The fonts are the app's own (`Flim/Resources/Fonts`).

```
node social/promo/founding-full/render.mjs
```

writes `out/` (not committed): `post.png`, `story.png`, `post@3x.png`, `story@3x.png`, and
`post-square-crop.png`, the grid's crop of the post.
