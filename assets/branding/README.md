# ReWhoop identity

The ReWhoop R/orbit mark was generated using the built-in imagegen tool on 2026-11-02. It is an independent app identity; original project attribution and licensing remain in their existing locations.

Source assets:
- `rewhoop-icon-source.png`: opaque mint/emerald R-and-orbit on ink navy.
- `rewhoop-icon-bw-source.png`: opaque white/black alternate.

Final primary prompt: “Production mobile app icon for ReWhoop. One bold continuous folded ribbon combines an R monogram with a looping orbit/return motion, emerald-to-electric-mint on deep ink navy, crisp silhouette and generous safe margins. No text, hearts, medical cross, literal ECG graph, device, border or WHOOP logo.”

Alternate prompt: “Preserve the R/orbit geometry and placement; a clean opaque white mark on an opaque black background, smooth edges, no extra objects or text.”

Transparent extraction drafts had edge artifacts and are not project inputs. Launcher sizes and platform-specific safe padding are build derivatives of the source identity.

Regenerate platform assets with `dart run tool/generate_rewhoop_branding.dart`;
check dimensions, opaque RGB catalogs and adaptive safe bounds with the same
command plus `--verify`. The wrapper uses pinned `flutter_launcher_icons 0.13.1`
and restores the exact Xcode project bytes to avoid that version's broad
`ASSETCATALOG_*` rewrite. It also fills the existing iOS BW catalog, Watch 1024
icon and legacy Android mipmap resources. No bundle or channel names change.

The adaptive canvas is 108dp with the source inset to an 88dp tile; the approved
R/orbit remains inside the central 66dp safe region. Android monochrome remains
unsupported: an opaque black/white plate is not an alpha mask. Native launch
screens retain their existing plain backgrounds; Flutter's splash and welcome
view use the bundled ReWhoop icon. Widget metric symbols and the accessory
picker's photo of the actual band retain their meaning.

The generator writes optional 48px and 192px previews into ignored
`dist/branding-preview/` for visual inspection.
