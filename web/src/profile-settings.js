import {
  EDITOR_CONTROLS,
  FILM_FORMATS,
  PROFILE_MENUS,
} from "./generated/controls.js";

export const PROFILE_CONTROLS = EDITOR_CONTROLS.filter(
  (c) => c.webTransform === "profile",
).map((c) => ({
  ...c,
  choices: c.choices || PROFILE_MENUS[c.field],
}));
export const profileDefault = (c) =>
  c.scale?.neutral ??
  (c.curve
    ? c.curve.handles.map(() => c.curve.neutral)
    : c.kind === "toggle"
      ? c.restingOn
      : c.choices?.[0]?.id);
export const hasProfileSettings = (edit) =>
  !!edit.format ||
  !!edit.filters?.length ||
  Object.entries(edit.profile || {}).some(([field, value]) => {
    const control = PROFILE_CONTROLS.find((c) => c.field === field);
    return (
      control &&
      control.section !== "printHdr" &&
      control.section !== "hdrHighlights" &&
      (field === "halationReturn" ||
        JSON.stringify(value) !== JSON.stringify(profileDefault(control)))
    );
  });
export const profileMedium = (edit, stock) =>
  stock?.profile?.media?.[edit.medium || stock.defaultMedium];
export function profileControl(c, edit, stock) {
  const medium = profileMedium(edit, stock);
  return {
    ...c,
    scale: stock?.profile?.scales?.[c.field] || c.scale,
    choices:
      c.field === "printLight"
        ? medium?.viewingLights || c.choices
        : stock?.profile?.choices?.[c.field] || c.choices,
  };
}
export function profileControlAvailable(c, edit, stock) {
  // An HDR source's range is read the same with or without a film.
  if (c.section === "hdrHighlights") return true;
  if (c.section === "printHdr") {
    const medium = edit.medium || stock?.defaultMedium || "screen";
    return medium !== "negative" && medium !== "cineon-log";
  }
  if (!stock?.available.includes(c.field)) return false;
  const medium = profileMedium(edit, stock);
  if (c.section === "printLamp") return !!medium?.enlarger;
  switch (c.field) {
    case "printLight":
      return (medium?.viewingLights.length || 0) > 1;
    case "printSurface":
      return !!medium?.surface;
    case "printExposure":
      // The print's own exposure, wherever a print is timed (PrintExposure.applies).
      return !!(medium?.screenConversion || medium?.enlarger || medium?.printerLights);
    case "printCyan":
    case "printMagenta":
    case "printYellow":
      // The print's own colour, wherever a colour print is timed (PrintColour.applies).
      return !!medium?.printColour;
    case "screenExposure":
      return !!medium?.screenConversion;
    case "screenCyan":
    case "screenMagenta":
    case "screenYellow":
      return !!medium?.screenCMY;
    case "screenRedBand":
    case "screenGreenBand":
    case "screenBlueBand":
      return !!medium?.receiverBands;
    case "labScanDodging":
    case "labScanLook":
      return !!medium?.labScan;
    case "printerRed":
    case "printerGreen":
    case "printerBlue":
      return !!medium?.printerLights;
    case "screenGrade":
      return (
        !!medium?.screenGrade && edit.digitalReference !== "reference-exposure"
      );
    case "printCorrection":
      return !!medium?.correction;
    case "negativeViewing":
      return !!medium?.negative;
    case "highlightDetail":
    case "shadowDetail":
      return !!medium?.printDetail;
    case "filmGrainSize":
    case "filmColourGrain":
    case "filmRedLayer":
    case "filmGreenLayer":
    case "filmBlueLayer":
    case "filmScanSoftness":
      return edit.profile?.grainModel === "film";
    default:
      return true;
  }
}
export function profileRequestControls(edit, stock) {
  return Object.fromEntries(
    PROFILE_CONTROLS.filter(
      (c) =>
        profileControlAvailable(c, edit, stock) &&
        Object.hasOwn(edit.profile || {}, c.field),
    ).map((c) => {
      const active = profileControl(c, edit, stock),
        value = edit.profile[c.field];
      if (c.field === "push" && !active.scale.stops.includes(value))
        return [c.field, 0];
      if (
        active.choices &&
        !active.choices.some((choice) => choice.id === value)
      )
        return [c.field, profileDefault(active)];
      return [c.field, value];
    }),
  );
}
export function parseProfileSettings(edit) {
  if (edit.format != null && !FILM_FORMATS.some((f) => f.id === edit.format))
    throw new Error("Invalid film format.");
  if (
    edit.profile != null &&
    (typeof edit.profile !== "object" || Array.isArray(edit.profile))
  )
    throw new Error("Invalid film settings.");
  const profile = {};
  for (const [field, value] of Object.entries(edit.profile || {})) {
    const c = PROFILE_CONTROLS.find((c) => c.field === field);
    let valid = false;
    if (c?.scale)
      valid =
        Number.isFinite(value) &&
        value >= c.scale.admittedMin &&
        value <= c.scale.admittedMax;
    else if (c?.curve)
      valid =
        Array.isArray(value) &&
        value.length === c.curve.handles.length &&
        value.every(
          (v) => Number.isFinite(v) && v >= c.curve.min && v <= c.curve.max,
        );
    else if (c?.kind === "toggle") valid = typeof value === "boolean";
    else if (c?.choices)
      valid = c.choices.some((choice) => choice.id === value);
    if (!valid) throw new Error("Invalid film settings.");
    profile[field] = value;
  }
  return { format: edit.format ?? null, profile };
}

// A photo's film settings with `field` set. Separation sets both colour pairs' reach, as the Mac
// app's does, so a pair set on its own gives way to it.
export function withProfileField(profile, field, value) {
  const next = { ...profile };
  if (value === undefined) delete next[field];
  else next[field] = value;
  if (field === "couplerReach") {
    delete next.couplerRedGreen;
    delete next.couplerGreenBlue;
  }
  return next;
}
