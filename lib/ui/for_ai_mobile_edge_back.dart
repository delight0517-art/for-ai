const double kForAiMobileEdgeBackWidth = 16.0;

double forAiMobileEdgeBackZoneWidth(double leftSafePadding) {
  return kForAiMobileEdgeBackWidth +
      (leftSafePadding > 0 ? leftSafePadding : 0.0);
}

bool shouldCompleteForAiEdgeBackSwipe({
  required double startX,
  required double distance,
  required double velocityX,
  double leftSafePadding = 0.0,
}) {
  final maxStartX = forAiMobileEdgeBackZoneWidth(leftSafePadding);
  if (startX < 0 || startX > maxStartX || distance < 0) return false;
  return distance >= 80 || velocityX >= 600;
}
