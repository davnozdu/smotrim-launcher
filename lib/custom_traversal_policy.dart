import 'dart:math';

import 'package:flutter/material.dart';

/// This traversal policy manage the up and down direction to be totally
/// predictable.
/// Going up or down will always go to the next or previous row. All other
/// traversal policy try to be smart, and in some cases can skip rows when
/// going up or down.
class RowByRowTraversalPolicy extends FocusTraversalPolicy with DirectionalFocusTraversalPolicyMixin {
  @override
  Iterable<FocusNode> sortDescendants(Iterable<FocusNode> descendants, FocusNode currentNode) => descendants;

  @override
  bool inDirection(FocusNode currentNode, TraversalDirection direction) {
    final FocusScopeNode? scope = currentNode.nearestScope;
    if (scope == null) {
      return super.inDirection(currentNode, direction);
    }

    FocusNode? nextNode = _findNextNode(scope, currentNode, direction);
    if (nextNode != null &&
        (direction == TraversalDirection.up || direction == TraversalDirection.down)) {
      // Going up past a tall spacer, the previous row is hidden above the screen
      // and the app bar is nearer. Stay within the scrolled content while it has
      // anywhere to go. Rarely needed, hence a second pass and not a check on
      // every node of the first.
      final ScrollableState? content = _outermostScrollable(currentNode);
      if (content != null && _outermostScrollable(nextNode) != content) {
        nextNode = _findNextNode(scope, currentNode, direction, within: content) ?? nextNode;
      }
    }
    if (nextNode == null) {
      if (direction == TraversalDirection.left || direction == TraversalDirection.right) {
        return false;
      }
      return super.inDirection(currentNode, direction);
    }
    nextNode.requestFocus();
    return true;
  }

  /// The page a node scrolls with; a card's own row is a scrollable inside it.
  static ScrollableState? _outermostScrollable(FocusNode node) =>
      node.context?.findRootAncestorStateOfType<ScrollableState>();

  /// Single-pass equivalent of [NodeSearcher.findCandidates] followed by
  /// [NodeSearcher.findBestFocusNode], kept separate because this runs on every
  /// single d-pad press.
  ///
  /// The two-step version copied the node list, wrapped every entry in a
  /// throwaway object, unwrapped it again, and re-read [FocusNode.rect] — which
  /// walks the render tree to compute a global transform — several times per
  /// node. With a screenful of app cards that added up to hundreds of transform
  /// computations and allocations per key press, which is exactly the kind of
  /// per-input cost a remote-driven UI cannot afford.
  FocusNode? _findNextNode(
      FocusScopeNode scope, FocusNode currentNode, TraversalDirection direction,
      {ScrollableState? within}) {
    final Offset from = currentNode.rect.center;
    final int fromX = from.dx.round();
    final double fromY = from.dy;
    const double tolerance = Geometry.rowTolerance;

    FocusNode? best;
    int bestX = 0;
    double bestY = 0;
    double bestDistanceSquared = 0;

    for (final FocusNode node in scope.traversalDescendants) {
      if (within != null && _outermostScrollable(node) != within) continue;
      final Offset center = node.rect.center; // Read exactly once per node.
      final int x = center.dx.round();
      final double y = center.dy;

      // Same filtering as findCandidates(): strictly in the requested
      // direction, and for left/right also on the same row as the origin.
      // Rows are compared with a tolerance: the zoom of the focused card shifts
      // its centre by a few pixels, and an exact match then lost its neighbours.
      // These comparisons also exclude currentNode itself.
      switch (direction) {
        case TraversalDirection.up:
          if (fromY - y <= tolerance) continue;
          break;
        case TraversalDirection.down:
          if (y - fromY <= tolerance) continue;
          break;
        case TraversalDirection.left:
          if (x >= fromX || (y - fromY).abs() > tolerance) continue;
          break;
        case TraversalDirection.right:
          if (x <= fromX || (y - fromY).abs() > tolerance) continue;
          break;
      }

      final int dx = x - fromX;
      final double dy = y - fromY;
      // Squared distance: same ordering as the sqrt the original compared on.
      final double distanceSquared = dx * dx + dy * dy;

      if (best == null) {
        best = node;
        bestX = x;
        bestY = y;
        bestDistanceSquared = distanceSquared;
        continue;
      }

      // Same pairwise rule as findBestFocusNode(): prefer the nearest row (or
      // column), then the closest candidate within it.
      bool challengerWins;
      switch (direction) {
        case TraversalDirection.up:
          challengerWins = y - bestY > tolerance;
          break;
        case TraversalDirection.down:
          challengerWins = bestY - y > tolerance;
          break;
        case TraversalDirection.left:
          challengerWins = x > bestX;
          break;
        case TraversalDirection.right:
          challengerWins = x < bestX;
          break;
      }

      if (!challengerWins &&
          (y - bestY).abs() <= tolerance &&
          distanceSquared < bestDistanceSquared) {
        challengerWins = true;
      }

      if (challengerWins) {
        best = node;
        bestX = x;
        bestY = y;
        bestDistanceSquared = distanceSquared;
      }
    }

    return best;
  }
}

class NodeSearcher {
  final TraversalDirection directionToSearch;

  NodeSearcher(this.directionToSearch);

  /// should be called first
  List<CandidateNode> findCandidates(List<FocusNode> nodes, FocusNode from) {
    List<FocusNode> copy = List.from(nodes, growable: true);

    switch (directionToSearch) {
      case TraversalDirection.up:
        copy.removeWhere((element) => element.isBelowOrEquals(from));
        break;
      case TraversalDirection.down:
        copy.removeWhere((element) => element.isAboveOrEquals(from));
        break;
      case TraversalDirection.right:
        copy.removeWhere((element) => element.isLeftToOrEquals(from) || !element.isOnTheSameRow(from));
        break;
      case TraversalDirection.left:
        copy.removeWhere((element) => element.isRightToOrEquals(from) || !element.isOnTheSameRow(from));
        break;
    }
    return toCandidateNodes(copy);
  }

  FocusNode findBestFocusNode(List<CandidateNode> nodes, FocusNode from) {
    List<FocusNode> candidates = toFocusNodes(nodes);

    return candidates.reduce((bestNode, challenger) {
      if (directionToSearch == TraversalDirection.down && challenger.isAbove(bestNode)) {
        return challenger;
      } else if (directionToSearch == TraversalDirection.up && challenger.isBelow(bestNode)) {
        return challenger;
      } else if (directionToSearch == TraversalDirection.left && challenger.isRightTo(bestNode)) {
        return challenger;
      } else if (directionToSearch == TraversalDirection.right && challenger.isLeftTo(bestNode)) {
        return challenger;
      }
      // compute the element which is the closest horizontally
      if (challenger.isOnTheSameRow(bestNode) && challenger.distance(from) < bestNode.distance(from)) {
        return challenger;
      }
      return bestNode;
    });
  }
}

/// An internal object to use the [NodeSearcher] class as expected
class CandidateNode {
  final FocusNode node;

  CandidateNode(this.node);
}

/// Some conversion utilities used internally
List<CandidateNode> toCandidateNodes(List<FocusNode> nodes) => nodes.map((e) => CandidateNode(e)).toList();

List<FocusNode> toFocusNodes(List<CandidateNode> nodes) => nodes.map((e) => e.node).toList();

/// A few extension methods to the [FocusNode] to be able to compare their
/// respective position easily.
extension Geometry on FocusNode {
  /// Vertical tolerance to account for focus card zoom animations (1.1x - 1.15x),
  /// outline borders, and subpixel rendering variance on TV panels.
  static const double rowTolerance = 16.0;

  bool isBelow(FocusNode other) {
    return (rect.center.dy - other.rect.center.dy) > rowTolerance;
  }

  bool isBelowOrEquals(FocusNode other) {
    return (rect.center.dy - other.rect.center.dy) >= -rowTolerance;
  }

  bool isRightTo(FocusNode other) {
    return rect.center.dx.round() > other.rect.center.dx.round();
  }

  bool isRightToOrEquals(FocusNode other) {
    return rect.center.dx.round() >= other.rect.center.dx.round();
  }

  bool isLeftTo(FocusNode other) {
    return rect.center.dx.round() < other.rect.center.dx.round();
  }

  bool isLeftToOrEquals(FocusNode other) {
    return rect.center.dx.round() <= other.rect.center.dx.round();
  }

  bool isAbove(FocusNode other) {
    return (other.rect.center.dy - rect.center.dy) > rowTolerance;
  }

  bool isAboveOrEquals(FocusNode other) {
    return (other.rect.center.dy - rect.center.dy) >= -rowTolerance;
  }

  bool isOnTheSameRow(FocusNode other) {
    return (rect.center.dy - other.rect.center.dy).abs() <= rowTolerance;
  }

  double distance(FocusNode other) {
    return sqrt(pow(rect.center.dx.round() - other.rect.center.dx.round(), 2) +
        pow(rect.center.dy.round() - other.rect.center.dy.round(), 2));
  }
}
