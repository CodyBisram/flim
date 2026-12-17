# The founding hundred is full ("the hundredth")

Built in the app's own Desk language (`Flim/Views/Desk.swift`, `Flim/V2` on main): every photograph
is a cream print lying loose on the paper desk, and no type goes over a photograph.

- The hundredth print lies on top of the ones before it, 3:4 window never cropped, the app's print
  proportions (border 16/340, foot 93/340), the date burned into its corner in the segment stamp
  (`12 17 '26`), "the hundredth" in Caslon italic in its foot.
- The Founding 100 seal is pressed across the print's foot onto the desk, on cream, where it reads:
  "FOUNDING 100" on the arc, "No 100" in Caslon (the app's "No N"), "2026". It is the app's
  `SealArt` (`Flim/Views/DeskComponents.swift`) redrawn in SVG with the same numbers.
- "The founding hundred is full." in Libre Caslon Text, "100 OF 100 · FLIM" in IBM Plex Mono, and
  "Use code JOINUS before Sunday, December 20." in Caslon italic with the code in mono, the
  app's own fonts. On the post every word sits inside the central 1080 x 1080 for the grid's crop.

Photos: the Bali and Italy rolls (bamboo pool on top, wisteria and an ocean sunset under it).

```
node social/promo/founding-full/render.mjs
```

writes `out/` (not committed): `post.png` (1080x1350), `story.png` (1080x1920), the `@3x` versions,
and `post-square-crop.png`.
