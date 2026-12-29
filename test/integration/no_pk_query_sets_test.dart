import 'package:spacetimedb_sdk/codegen.dart';
import 'package:test/test.dart';

import '../generated/client.dart';
import '../generated/score_line.dart';
import '../helpers/integration_test_helper.dart';

const _timeout = Duration(seconds: 10);

void main() {
  setUpAll(ensureTestEnvironment);
  tearDownAll(cleanupTestEnvironment);

  late SpacetimeDbClient client;

  setUp(() async {
    client = await SpacetimeDbClient.create(
      host: 'localhost:3000',
      database: 'notesdb',
      authStorage: InMemoryTokenStore(),
    );
    await client.connect();
    await client.subscriptions.onInitialConnection.first.timeout(_timeout);
    for (final team in ['red', 'blue']) {
      await client.reducers.deleteScoreLines(team: team).timeout(_timeout);
    }
    await client.reducers.addScoreLine(team: 'red', points: 1);
    await client.reducers.addScoreLine(team: 'red', points: 2);
    await client.reducers.addScoreLine(team: 'blue', points: 7);
  });

  tearDown(() => client.disconnect());

  Set<String> lines() => {
    for (final ScoreLine line in client.scoreLine.rows.value)
      '${line.team}:${line.points}',
  };

  Future<void> settle() => Future<void>.delayed(const Duration(seconds: 1));

  test('two query sets on a table without a primary key keep their own rows '
      'through updates, an overlap and an unsubscribe', () async {
    final red = await client.subscriptions
        .subscribe(["SELECT * FROM score_line WHERE team = 'red'"])
        .timeout(_timeout);
    final blue = await client.subscriptions
        .subscribe(["SELECT * FROM score_line WHERE team = 'blue'"])
        .timeout(_timeout);
    expect(lines(), {'red:1', 'red:2', 'blue:7'});

    await client.reducers.addScoreLine(team: 'blue', points: 8);
    await settle();
    expect(lines(), {'red:1', 'red:2', 'blue:7', 'blue:8'});

    final all = await client.subscriptions
        .subscribe(['SELECT * FROM score_line'])
        .timeout(_timeout);
    expect(client.scoreLine.count(), 4);

    client.subscriptions.unsubscribe(red);
    client.subscriptions.unsubscribe(all);
    await settle();
    expect(lines(), {'blue:7', 'blue:8'});

    await client.reducers.deleteScoreLines(team: 'blue');
    await settle();
    expect(lines(), isEmpty);
    client.subscriptions.unsubscribe(blue);
  });
}
