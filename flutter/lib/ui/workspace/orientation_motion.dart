// Pure 2D dihedral (D4) spring orientation math for PhotoCanvas.
//
// Why pure 2D affine (no 3D Z-perspective, scale clamped away from 0):
// macOS AppKitView (FlutterMutatorView.mm) projects platform views via 2D affine CATransform3D
// and hides the view if finalBoundingRect becomes empty (scale == 0). Cosine foreshortening
// clamped to |scale| >= minScale with a subtle cross-axis squeeze gives a tactile physical
// card-flip feel at 120 fps with zero hide-flash on Metal AppKitView and Web CanvasKit alike.
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../model/crop.dart' show FrameMove;

/// Target orientation parameters relative to the currently displayed buffer.
class OrientationPose {
  const OrientationPose({
    this.angle = 0,
    this.flipX = 0,
    this.flipY = 0,
  });

  /// Screen-plane rotation angle in radians (applied before [flipX]/[flipY]).
  final double angle;

  /// Horizontal card-flip angle in radians (`0` = unflipped, `π` = mirrored left ↔ right).
  final double flipX;

  /// Vertical card-flip angle in radians (`0` = unflipped, `π` = mirrored top ↔ bottom).
  final double flipY;

  /// Parity of the combined mirror operations (+1 for proper rotation, -1 for reflection).
  double get parity => ((flipX / math.pi).round() + (flipY / math.pi).round()).isEven ? 1.0 : -1.0;

  bool get isIdentity =>
      _angleRemainder(angle).abs() < 1e-4 &&
      _evenPiRemainder(flipX).abs() < 1e-4 &&
      _evenPiRemainder(flipY).abs() < 1e-4;

  static double _angleRemainder(double a) {
    final r = a % (2 * math.pi);
    return r > math.pi ? r - 2 * math.pi : (r < -math.pi ? r + 2 * math.pi : r);
  }

  static double _evenPiRemainder(double a) => _angleRemainder(a);
}

/// Rebased spring state (current position, velocity, and target) after a newly oriented engine
/// buffer replaces the previous buffer on screen.
class RebasedOrientation {
  const RebasedOrientation({
    required this.curAngle,
    required this.velAngle,
    required this.targetAngle,
    required this.curFlipX,
    required this.velFlipX,
    required this.targetFlipX,
    required this.curFlipY,
    required this.velFlipY,
    required this.targetFlipY,
  });

  final double curAngle, velAngle, targetAngle;
  final double curFlipX, velFlipX, targetFlipX;
  final double curFlipY, velFlipY, targetFlipY;
}

abstract final class OrientationMotion {
  /// Minimum non-zero scale magnitude so macOS AppKitView never collapses to an empty rect.
  static const double minScale = 0.025;

  /// Cosine foreshortening clamped away from zero to preserve sign and non-empty platform bounds.
  static double safeCos(double radians) {
    final c = math.cos(radians);
    if (c.abs() >= minScale) return c;
    return c < 0 ? -minScale : minScale;
  }

  /// Pure 2D affine matrix `Diag(sx * scale, sy * scale) * RotateZ(angle)`.
  static Matrix4 matrix({
    required double angle,
    required double flipX,
    required double flipY,
    double scale = 1.0,
  }) {
    final sx = safeCos(flipX) * (1.0 - 0.045 * math.sin(flipY).abs()) * scale;
    final sy = safeCos(flipY) * (1.0 - 0.045 * math.sin(flipX).abs()) * scale;
    final c = math.cos(angle);
    final s = math.sin(angle);
    // Column-major: col0 = (sx*c, sy*s, 0, 0), col1 = (-sx*s, sy*c, 0, 0).
    return Matrix4(
      sx * c, sy * s, 0, 0,
      -sx * s, sy * c, 0, 0,
      0, 0, 1, 0,
      0, 0, 0, 1,
    );
  }

  /// Applies a screen-space [FrameMove] to [pose], returning the new continuous target pose.
  static OrientationPose applyMove(OrientationPose pose, FrameMove move) => switch (move) {
        FrameMove.left => OrientationPose(
            angle: pose.angle + pose.parity * (-math.pi / 2),
            flipX: pose.flipX,
            flipY: pose.flipY,
          ),
        FrameMove.right => OrientationPose(
            angle: pose.angle + pose.parity * (math.pi / 2),
            flipX: pose.flipX,
            flipY: pose.flipY,
          ),
        FrameMove.mirror => OrientationPose(
            angle: pose.angle,
            flipX: pose.flipX + math.pi,
            flipY: pose.flipY,
          ),
        FrameMove.upsideDown => OrientationPose(
            angle: pose.angle,
            flipX: pose.flipX,
            flipY: pose.flipY + math.pi,
          ),
      };

  /// Shortest discrete pose taking a buffer rendered at `(fromRot, fromFlip)` to `(toRot, toFlip)`.
  static OrientationPose relativePose({
    required int fromRot,
    required bool fromFlip,
    required int toRot,
    required bool toFlip,
  }) {
    final dFlip = toFlip != fromFlip;
    final dTurns = ((fromFlip ? (fromRot - toRot) : (toRot - fromRot)) % 4 + 4) % 4;
    if (!dFlip) {
      final signed = dTurns == 3 ? -1 : dTurns;
      return OrientationPose(angle: -signed * (math.pi / 2));
    }
    if (dTurns == 0) {
      return const OrientationPose(flipX: math.pi);
    }
    if (dTurns == 2) {
      return const OrientationPose(flipY: math.pi);
    }
    // Reflection + ±90° turn: F * R(dTurns) = Diag(-1, 1) * RotateZ(-dTurns * π/2).
    final signed = dTurns == 3 ? -1 : dTurns;
    return OrientationPose(angle: -signed * (math.pi / 2), flipX: math.pi);
  }

  /// Advances [pose] smoothly for an indirect orientation jump (Undo, Redo, Reset, Load Edits)
  /// from `(oldEditRot, oldEditFlip)` to `(newEditRot, newEditFlip)`.
  static OrientationPose applyIndirectJump(
    OrientationPose pose, {
    required int oldEditRot,
    required bool oldEditFlip,
    required int newEditRot,
    required bool newEditFlip,
  }) {
    final step = relativePose(
      fromRot: oldEditRot,
      fromFlip: oldEditFlip,
      toRot: newEditRot,
      toFlip: newEditFlip,
    );
    var next = pose;
    if (step.angle != 0) {
      next = OrientationPose(
        angle: next.angle + next.parity * step.angle,
        flipX: next.flipX,
        flipY: next.flipY,
      );
    }
    if (step.flipX != 0) {
      next = OrientationPose(
        angle: next.angle,
        flipX: next.flipX + step.flipX,
        flipY: next.flipY,
      );
    }
    if (step.flipY != 0) {
      next = OrientationPose(
        angle: next.angle,
        flipX: next.flipX,
        flipY: next.flipY + step.flipY,
      );
    }
    return next;
  }

  /// Atomically rebases in-flight (or settled) spring state when the displayed buffer changes
  /// from `(oldShownRot, oldShownFlip)` to `(newShownRot, newShownFlip)` so rendered screen
  /// pixels remain bit-for-bit continuous on the handoff frame.
  static RebasedOrientation rebase({
    required int oldShownRot,
    required bool oldShownFlip,
    required int newShownRot,
    required bool newShownFlip,
    required double curAngle,
    required double velAngle,
    required double targetAngle,
    required double curFlipX,
    required double velFlipX,
    required double targetFlipX,
    required double curFlipY,
    required double velFlipY,
    required double targetFlipY,
  }) {
    final dFlip = newShownFlip != oldShownFlip;
    final dTurns = ((oldShownFlip ? (oldShownRot - newShownRot) : (newShownRot - oldShownRot)) % 4 + 4) % 4;
    const twoPi = 2 * math.pi;

    double nearestShift(double target, double residue) {
      final k = ((-target - residue) / twoPi).round();
      return residue + k * twoPi;
    }

    // Canonicalize `Diag(-sx, -sy) * Rz(θ) == Diag(sx, sy) * Rz(θ + π)` whenever both flip axes
    // target an odd multiple of π (e.g. Flip H + Flip V + 180°), preserving exact pixel continuity
    // at every intermediate spring angle since cos(φ + π) = -cos(φ) and |sin(φ + π)| = |sin(φ)|.
    RebasedOrientation canonicalize(RebasedOrientation r) {
      final oddX = (r.targetFlipX / math.pi).round().isOdd;
      final oddY = (r.targetFlipY / math.pi).round().isOdd;
      if (!oddX || !oddY) return r;
      final sx = nearestShift(r.targetFlipX, math.pi);
      final sy = nearestShift(r.targetFlipY, math.pi);
      final sa = nearestShift(r.targetAngle, math.pi);
      return RebasedOrientation(
        curAngle: r.curAngle + sa,
        velAngle: r.velAngle,
        targetAngle: r.targetAngle + sa,
        curFlipX: r.curFlipX + sx,
        velFlipX: r.velFlipX,
        targetFlipX: r.targetFlipX + sx,
        curFlipY: r.curFlipY + sy,
        velFlipY: r.velFlipY,
        targetFlipY: r.targetFlipY + sy,
      );
    }

    if (!dFlip) {
      final shiftA = nearestShift(targetAngle, dTurns * (math.pi / 2));
      final shiftX = nearestShift(targetFlipX, 0);
      final shiftY = nearestShift(targetFlipY, 0);
      return canonicalize(RebasedOrientation(
        curAngle: curAngle + shiftA,
        velAngle: velAngle,
        targetAngle: targetAngle + shiftA,
        curFlipX: curFlipX + shiftX,
        velFlipX: velFlipX,
        targetFlipX: targetFlipX + shiftX,
        curFlipY: curFlipY + shiftY,
        velFlipY: velFlipY,
        targetFlipY: targetFlipY + shiftY,
      ));
    }

    // Prefer factoring through Flip Y when the active motion is a pure vertical flip.
    final preferY = (targetFlipY / math.pi).round().isOdd && !(targetFlipX / math.pi).round().isOdd;
    if (preferY) {
      final shiftY = nearestShift(targetFlipY, math.pi);
      final shiftX = nearestShift(targetFlipX, 0);
      final offset = dTurns * (math.pi / 2) - math.pi;
      final baseTarget = -(targetAngle + offset);
      final shiftA = nearestShift(baseTarget, 0);
      return canonicalize(RebasedOrientation(
        curAngle: -(curAngle + offset) + shiftA,
        velAngle: -velAngle,
        targetAngle: baseTarget + shiftA,
        curFlipX: curFlipX + shiftX,
        velFlipX: velFlipX,
        targetFlipX: targetFlipX + shiftX,
        curFlipY: curFlipY + shiftY,
        velFlipY: velFlipY,
        targetFlipY: targetFlipY + shiftY,
      ));
    }

    final shiftX = nearestShift(targetFlipX, math.pi);
    final shiftY = nearestShift(targetFlipY, 0);
    final offset = dTurns * (math.pi / 2);
    final baseTarget = -(targetAngle + offset);
    final shiftA = nearestShift(baseTarget, 0);
    return canonicalize(RebasedOrientation(
      curAngle: -(curAngle + offset) + shiftA,
      velAngle: -velAngle,
      targetAngle: baseTarget + shiftA,
      curFlipX: curFlipX + shiftX,
      velFlipX: velFlipX,
      targetFlipX: targetFlipX + shiftX,
      curFlipY: curFlipY + shiftY,
      velFlipY: velFlipY,
      targetFlipY: targetFlipY + shiftY,
    ));
  }
}
