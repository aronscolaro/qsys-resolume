# Set up the UCI in Q-SYS Designer

The plugin panels contain the 1200 × 750 layout and its linked controls. The [control-panel mockup](Control-Panel-Credit.png) shows a sample composition.

1. Install `Resolume Control.qplug` and add an instance to the schematic.
2. Create a 1200 × 750 UCI or select the touchscreen model. Add **Live**, **Layers & Clips**, **Outputs**, and **Preview** pages.
3. Open the corresponding plugin tab, select the controls and graphics with `Ctrl+A`, and copy them onto the UCI page. The copied controls stay linked to the plugin. Adjust their position and scale for the touchscreen.
4. Copy the `Resolume` style folder to the Designer Styles directory, usually `Documents\QSC\Q-SYS Designer\Styles`. Install it with **Tools → Manage UCI Styles** and select **Resolume** as the UCI style.
5. On **Live**, use `resolume-cue` on the column buttons and `resolume-blackout` on the Blackout button. Check that green playback, amber selection, and clip hit areas display as intended in the chosen viewer. Recopy the panels to apply the English labels in a UCI built with an earlier release.
6. Test in **Emulate**, then deploy to a bench Core and check the physical touch panel. Use **Tools → Export UCI** to save the assembled interface as a `.uci` file.

**Setup** and **Editing** are available in the Designer plugin panel. Copy the operator controls needed on the show touchscreen. Sample catalog and bridge configurations are in `examples`.

[Q-SYS UCI design](https://help.qsys.com/Content/Schematic_Library/user_control_interface.htm), [UCI styles](https://help.qsys.com/q-sys_10.4/Content/Schematic_Library/uci_styles.htm), [Export a UCI](https://help.qsys.com/q-sys_9.9/Content/Schematic_Library/import__export_UCIs.htm)
