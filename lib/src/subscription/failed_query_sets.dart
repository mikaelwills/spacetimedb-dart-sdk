class FailedQuerySets {
  final Set<int> _ids = {};

  bool contains(int querySetId) => _ids.contains(querySetId);

  void markFailed(int querySetId) => _ids.add(querySetId);

  void clear(int querySetId) => _ids.remove(querySetId);
}
