// How far the engine has come at launch (what `prepare` reports), for the startup progress card
// over the empty viewer.

class StartupState {
  const StartupState(this.value, this.label, {this.done = false});
  final double value;
  final String label;
  final bool done;

  static const initial = StartupState(0, 'Loading image engine');
  static const connecting = StartupState(10, 'Starting image engine');
  static const loadingFilms = StartupState(70, 'Loading films');
  static const ready = StartupState(100, 'Ready', done: true);
  static const failed = StartupState(100, 'Image engine unavailable', done: true);

  /// The engine this session develops on being made ready, by its name. The first launch of a
  /// build compiles its shaders.
  static StartupState preparing(String engine) => StartupState(40, 'Preparing $engine');
}
