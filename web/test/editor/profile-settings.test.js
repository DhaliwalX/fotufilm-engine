import test from "node:test";
import assert from "node:assert/strict";
import { defaultEdit, parseEdit } from "../../src/editor-state.js";
import {
  PROFILE_CONTROLS,
  hasProfileSettings,
  profileControlAvailable,
  profileRequestControls,
  withProfileField,
} from "../../src/profile-settings.js";

const stock = {
  available: PROFILE_CONTROLS.map((c) => c.field),
  defaultMedium: "screen",
  profile: {
    scales: { push: { neutral: 0, stops: [0, 2] } },
    choices: { shutter: [{ id: "off" }, { id: "30" }] },
    media: {
      screen: {
        screenConversion: true,
        screenGrade: true,
        screenCMY: true,
        printDetail: true,
        printColour: true,
        viewingLights: [{ id: "reference" }],
      },
      paper: {
        enlarger: true,
        correction: true,
        printDetail: true,
        printColour: true,
        viewingLights: [{ id: "reference" }, { id: "tungsten" }],
      },
      negative: {
        negative: true,
        viewingLights: [{ id: "reference" }, { id: "d50" }],
      },
    },
  },
};

test("explicit zero return stays an override and deleting it restores the native film default", () => {
  const edit = defaultEdit("gold200");
  assert.equal(hasProfileSettings(edit), false);
  edit.profile = { halationReturn: 0 };
  assert.equal(hasProfileSettings(edit), true);
  assert.deepEqual(profileRequestControls(edit, stock), { halationReturn: 0 });
  delete edit.profile.halationReturn;
  edit.profile.halationSpectrum = [0, 0, 0, 0, 0, 0, 0];
  assert.equal(hasProfileSettings(edit), false);
});

test("saved edits preserve native curves, printer toggles and all medium-specific viewing choices", () => {
  const edit = {
    ...defaultEdit("gold200"),
    profile: {
      halationSpectrum: [0, 0.2, 0.3, 0, -0.2, 0.5, 1],
      halationReturn: 0,
      printerEnabled: true,
      printerLamp: 3400,
      printLight: "d50",
      shutter: "30",
    },
  };
  const read = (profile) =>
    parseEdit(JSON.stringify({ version: 1, edit: { ...edit, profile } }), [
      "gold200",
    ]);
  assert.deepEqual(read(edit.profile).profile, edit.profile);
  for (const invalid of [
    { halationSpectrum: [0, 0] },
    { halationSpectrum: [0, 0, 0, 0, 0, 0, 100] },
    { printerEnabled: 1 },
    { printerLamp: 100 },
    { printLight: "missing" },
    { shutter: "31" },
    { halationReturn: -1 },
  ])
    assert.throws(() => read(invalid));
});

test("retained controls follow the selected stock and medium without losing saved values", () => {
  const edit = {
    ...defaultEdit("gold200"),
    profile: {
      push: 1,
      shutter: "60",
      printerEnabled: true,
      printerExposure: 1,
      negativeViewing: "scanner",
      screenGrade: 3,
      screenExposure: 1,
      printExposure: 0.5,
      printLight: "tungsten",
    },
  };
  assert.deepEqual(profileRequestControls(edit, stock), {
    push: 0,
    shutter: "off",
    printExposure: 0.5,
    screenGrade: 3,
    screenExposure: 1,
  });
  const paper = profileRequestControls({ ...edit, medium: "paper" }, stock);
  // The print's own exposure goes wherever a print is timed, not to a viewed negative.
  assert.equal(paper.printExposure, 0.5);
  assert.equal(
    profileRequestControls({ ...edit, medium: "negative" }, stock).printExposure,
    undefined,
  );
  assert.equal(paper.printerEnabled, true);
  assert.equal(paper.printerExposure, 1);
  assert.equal(paper.printLight, "tungsten");
  assert.equal(paper.negativeViewing, undefined);
  assert.equal(paper.screenGrade, undefined);
  const negative = profileRequestControls(
    { ...edit, medium: "negative" },
    stock,
  );
  assert.equal(negative.negativeViewing, "scanner");
  assert.equal(negative.printLight, "reference");
  assert.equal(negative.printerEnabled, undefined);
  assert.equal(edit.profile.push, 1);
  assert.equal(edit.profile.shutter, "60");
  const grade = PROFILE_CONTROLS.find((c) => c.field === "screenGrade");
  assert.equal(
    profileControlAvailable(
      grade,
      { ...edit, digitalReference: "reference-exposure" },
      stock,
    ),
    false,
  );
});

test("print detail is offered only where the medium prints light", () => {
  const edit = {
    ...defaultEdit("gold200"),
    profile: { shadowDetail: 0.5, highlightDetail: 0.4 },
  };
  for (const medium of ["screen", "paper"])
    assert.deepEqual(
      profileRequestControls({ ...edit, medium }, stock),
      { shadowDetail: 0.5, highlightDetail: 0.4 },
      medium,
    );
  assert.deepEqual(
    profileRequestControls({ ...edit, medium: "negative" }, stock),
    {},
  );
});

test("a photo's Separation sets both colour pairs, as the Mac app's does", () => {
  const profile = { couplerReach: 1, couplerRedGreen: 0.5, couplerGreenBlue: 2, couplerSelf: 2 };
  assert.deepEqual(withProfileField(profile, "couplerReach", 1.2),
    { couplerReach: 1.2, couplerSelf: 2 });
  assert.deepEqual(withProfileField(profile, "couplerSelf", undefined),
    { couplerReach: 1, couplerRedGreen: 0.5, couplerGreenBlue: 2 });
});

test("CMY edits round trip, remain saved on paper, and resume on Digital Reference", () => {
  const profile = { screenCyan: 0.25, screenMagenta: -0.15, screenYellow: 0.1 };
  const edit = parseEdit(JSON.stringify({ version: 1, edit: { ...defaultEdit("gold200"), profile } }), ["gold200"]);
  assert.deepEqual(edit.profile, profile);
  assert.deepEqual(profileRequestControls(edit, stock), profile);
  edit.medium = "paper";
  assert.deepEqual(profileRequestControls(edit, stock), {});
  assert.deepEqual(edit.profile, profile);
  edit.medium = "screen";
  assert.deepEqual(profileRequestControls(edit, stock), profile);
  for (const field of Object.keys(profile)) {
    assert.throws(() => parseEdit(JSON.stringify({ version: 1, edit: { ...edit, profile: { [field]: 1.1 } } }), ["gold200"]));
    delete edit.profile[field];
  }
  assert.equal(hasProfileSettings(edit), false);
});

test("print colour goes to every medium a colour print is timed on, and nowhere else", () => {
  const edit = {
    ...defaultEdit("gold200"),
    profile: { printCyan: -6, printMagenta: 0, printYellow: 12 },
  };
  for (const medium of ["screen", "paper"]) {
    const controls = profileRequestControls({ ...edit, medium }, stock);
    assert.deepEqual(
      [controls.printCyan, controls.printMagenta, controls.printYellow],
      [-6, 0, 12],
      medium,
    );
  }
  assert.equal(profileRequestControls({ ...edit, medium: "negative" }, stock).printCyan, undefined);
});
