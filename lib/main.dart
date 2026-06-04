import 'dart:convert';
import 'package:firebase_analytics/firebase_analytics.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';
import 'firebase_options.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  FlutterError.onError = FirebaseCrashlytics.instance.recordFlutterFatalError;
  await FirebaseAnalytics.instance.logEvent(name: 'app_opened');
  runApp(const App());
}

class App extends StatelessWidget {
  const App({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Star Wars Explorer',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(
        seedColor: Colors.indigo,
        brightness: Brightness.dark,
      ),
      useMaterial3: true,
    ),
    home: const HomePage(),
  );
}

class StarItem {
  final String uid, name, category;
  final bool favorite;

  const StarItem({
    required this.uid,
    required this.name,
    required this.category,
    this.favorite = false,
  });

  factory StarItem.fromApi(Map<String, dynamic> json, String category) =>
      StarItem(uid: '${json['uid']}', name: json['name'] ?? 'Unknown', category: category);

  factory StarItem.fromDb(Map<String, dynamic> map) => StarItem(
    uid: map['uid'],
    name: map['name'],
    category: map['category'],
    favorite: map['favorite'] == 1,
  );

  Map<String, dynamic> toDb() => {
    'uid': uid,
    'name': name,
    'category': category,
    'favorite': favorite ? 1 : 0,
  };

  StarItem copyWith({bool? favorite}) => StarItem(
    uid: uid,
    name: name,
    category: category,
    favorite: favorite ?? this.favorite,
  );
}

class StarDetails {
  final String uid, category, name;
  final Map<String, dynamic> properties;

  const StarDetails({
    required this.uid,
    required this.category,
    required this.name,
    required this.properties,
  });

  factory StarDetails.fromDb(Map<String, dynamic> map) => StarDetails(
    uid: map['uid'],
    category: map['category'],
    name: map['name'],
    properties: Map<String, dynamic>.from(jsonDecode(map['json'])),
  );

  Map<String, dynamic> toDb() => {
    'uid': uid,
    'category': category,
    'name': name,
    'json': jsonEncode(properties),
  };
}

class AppDatabase {
  AppDatabase._();

  static final instance = AppDatabase._();
  static Database? _database;

  Future<Database> get database async {
    if (_database != null) return _database!;

    final path = p.join(await getDatabasesPath(), 'star_wars.db');

    return _database = await openDatabase(
      path,
      version: 1,
      onCreate: (db, _) async {
        await db.execute(
          'CREATE TABLE items(uid TEXT NOT NULL, category TEXT NOT NULL, name TEXT NOT NULL, favorite INTEGER NOT NULL, PRIMARY KEY(uid, category))',
        );

        await db.execute(
          'CREATE TABLE details(uid TEXT NOT NULL, category TEXT NOT NULL, name TEXT NOT NULL, json TEXT NOT NULL, PRIMARY KEY(uid, category))',
        );
      },
    );
  }

  Future<void> saveItems(List<StarItem> items) async {
    final db = await database;

    for (final item in items) {
      final old = await getItem(item.uid, item.category);

      await db.insert(
        'items',
        item.copyWith(favorite: old?.favorite ?? false).toDb(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Future<List<StarItem>> getItems(String category) async {
    final rows = await (await database).query(
      'items',
      where: 'category = ?',
      whereArgs: [category],
      orderBy: 'name ASC',
    );

    return rows.map(StarItem.fromDb).toList();
  }

  Future<StarItem?> getItem(String uid, String category) async {
    final rows = await (await database).query(
      'items',
      where: 'uid = ? AND category = ?',
      whereArgs: [uid, category],
      limit: 1,
    );

    return rows.isEmpty ? null : StarItem.fromDb(rows.first);
  }

  Future<void> toggleFavorite(StarItem item) async {
    await (await database).update(
      'items',
      {'favorite': item.favorite ? 0 : 1},
      where: 'uid = ? AND category = ?',
      whereArgs: [item.uid, item.category],
    );
  }

  Future<List<StarItem>> getFavorites() async {
    final rows = await (await database).query(
      'items',
      where: 'favorite = ?',
      whereArgs: [1],
      orderBy: 'name ASC',
    );

    return rows.map(StarItem.fromDb).toList();
  }

  Future<void> saveDetails(StarDetails details) async {
    await (await database).insert(
      'details',
      details.toDb(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<StarDetails?> getDetails(String uid, String category) async {
    final rows = await (await database).query(
      'details',
      where: 'uid = ? AND category = ?',
      whereArgs: [uid, category],
      limit: 1,
    );

    return rows.isEmpty ? null : StarDetails.fromDb(rows.first);
  }

  Future<void> clearDetailsCache() async {
    await (await database).delete('details');
  }
}

class ApiService {
  static const baseUrl = 'https://www.swapi.tech/api';

  Future<List<StarItem>> fetchList(String category) async {
    final response = await http
        .get(Uri.parse('$baseUrl/$category?page=1&limit=20'))
        .timeout(const Duration(seconds: 10));

    if (response.statusCode != 200) throw Exception('API error');

    return (jsonDecode(response.body)['results'] as List)
        .map((item) => StarItem.fromApi(item, category))
        .toList();
  }

  Future<StarDetails> fetchDetails(String category, String uid) async {
    final response = await http
        .get(Uri.parse('$baseUrl/$category/$uid'))
        .timeout(const Duration(seconds: 10));

    if (response.statusCode != 200) throw Exception('Details error');

    final props = Map<String, dynamic>.from(
      jsonDecode(response.body)['result']['properties'],
    );

    return StarDetails(
      uid: uid,
      category: category,
      name: props['name'] ?? props['title'] ?? 'Unknown',
      properties: props,
    );
  }
}

class Repository {
  final api = ApiService();
  final db = AppDatabase.instance;

  Future<List<StarItem>> getList(String category, {bool refresh = false}) async {
    if (!refresh) {
      final local = await db.getItems(category);
      if (local.isNotEmpty) return local;
    }

    try {
      await db.saveItems(await api.fetchList(category));
      return db.getItems(category);
    } catch (_) {
      final local = await db.getItems(category);
      if (local.isNotEmpty) return local;
      rethrow;
    }
  }

  Future<StarDetails> getDetails(StarItem item, {bool refresh = false}) async {
    if (!refresh) {
      final local = await db.getDetails(item.uid, item.category);
      if (local != null) return local;
    }

    try {
      final details = await api.fetchDetails(item.category, item.uid);
      await db.saveDetails(details);
      return details;
    } catch (_) {
      final local = await db.getDetails(item.uid, item.category);
      if (local != null) return local;
      rethrow;
    }
  }

  Future<void> toggleFavorite(StarItem item) async {
    await db.toggleFavorite(item);

    await FirebaseAnalytics.instance.logEvent(
      name: 'favorite_toggled',
      parameters: {
        'uid': item.uid,
        'category': item.category,
      },
    );
  }

  Future<List<StarItem>> getFavorites() => db.getFavorites();
}

final repository = Repository();

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int selectedIndex = 0;

  final pages = const [
    ListPage(title: 'Postacie', category: 'people'),
    ListPage(title: 'Planety', category: 'planets'),
    FavoritesPage(),
    SettingsPage(),
  ];

  Future<void> changeTab(int index) async {
    setState(() => selectedIndex = index);

    await FirebaseAnalytics.instance.logEvent(
      name: 'navigation_changed',
      parameters: {'tab_index': index},
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: pages[selectedIndex],
    bottomNavigationBar: NavigationBar(
      selectedIndex: selectedIndex,
      onDestinationSelected: changeTab,
      destinations: const [
        NavigationDestination(icon: Icon(Icons.person), label: 'Postacie'),
        NavigationDestination(icon: Icon(Icons.public), label: 'Planety'),
        NavigationDestination(icon: Icon(Icons.star), label: 'Ulubione'),
        NavigationDestination(icon: Icon(Icons.settings), label: 'Ustawienia'),
      ],
    ),
  );
}

class ListPage extends StatefulWidget {
  final String title, category;

  const ListPage({
    super.key,
    required this.title,
    required this.category,
  });

  @override
  State<ListPage> createState() => _ListPageState();
}

class _ListPageState extends State<ListPage> {
  late Future<List<StarItem>> futureItems = repository.getList(widget.category);
  String searchText = '';

  Future<void> refresh() async {
    await FirebaseAnalytics.instance.logEvent(
      name: 'data_refreshed',
      parameters: {'category': widget.category},
    );

    setState(() {
      futureItems = repository.getList(widget.category, refresh: true);
    });

    await futureItems;
  }

  List<StarItem> filterItems(List<StarItem> items) {
    final q = searchText.trim().toLowerCase();

    return q.isEmpty
        ? items
        : items.where((item) => item.name.toLowerCase().contains(q)).toList();
  }

  Future<void> openDetails(StarItem item) async {
    await FirebaseAnalytics.instance.logEvent(
      name: 'details_opened',
      parameters: {
        'uid': item.uid,
        'category': item.category,
      },
    );

    if (!mounted) return;

    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => DetailsPage(item: item)),
    );
  }

  Future<void> toggleFavoriteAndReload(StarItem item) async {
    await repository.toggleFavorite(item);

    setState(() {
      futureItems = repository.getList(widget.category);
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(widget.title),
      actions: [
        IconButton(
          onPressed: refresh,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: TextField(
            decoration: const InputDecoration(
              labelText: 'Szukaj',
              prefixIcon: Icon(Icons.search),
              border: OutlineInputBorder(),
            ),
            onChanged: (value) {
              setState(() => searchText = value);
            },
          ),
        ),
        Expanded(
          child: FutureList<StarItem>(
            future: futureItems,
            emptyText: 'Brak danych.',
            errorText: 'Nie udało się pobrać danych.',
            onRetry: refresh,
            builder: (items) {
              final filtered = filterItems(items);

              if (filtered.isEmpty) {
                return const Center(child: Text('Brak danych.'));
              }

              return RefreshIndicator(
                onRefresh: refresh,
                child: ListView.builder(
                  padding: const EdgeInsets.all(12),
                  itemCount: filtered.length,
                  itemBuilder: (_, i) {
                    final item = filtered[i];

                    return Card(
                      child: ListTile(
                        leading: CircleAvatar(child: Text(item.uid)),
                        title: Text(item.name),
                        subtitle: Text(item.category),
                        trailing: IconButton(
                          icon: Icon(
                            item.favorite ? Icons.star : Icons.star_border,
                          ),
                          onPressed: () => toggleFavoriteAndReload(item),
                        ),
                        onTap: () => openDetails(item),
                      ),
                    );
                  },
                ),
              );
            },
          ),
        ),
      ],
    ),
  );
}

class DetailsPage extends StatefulWidget {
  final StarItem item;

  const DetailsPage({
    super.key,
    required this.item,
  });

  @override
  State<DetailsPage> createState() => _DetailsPageState();
}

class _DetailsPageState extends State<DetailsPage> {
  late Future<StarDetails> futureDetails = repository.getDetails(widget.item);

  Future<void> refresh() async {
    await FirebaseAnalytics.instance.logEvent(
      name: 'details_refreshed',
      parameters: {
        'uid': widget.item.uid,
        'category': widget.item.category,
      },
    );

    setState(() {
      futureDetails = repository.getDetails(widget.item, refresh: true);
    });

    await futureDetails;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(widget.item.name),
      actions: [
        IconButton(
          onPressed: refresh,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: FutureBuilder<StarDetails>(
      future: futureDetails,
      builder: (_, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }

        if (snapshot.hasError) {
          return ErrorView(
            text: 'Nie udało się pobrać szczegółów.',
            onRetry: refresh,
          );
        }

        final details = snapshot.data!;

        return RefreshIndicator(
          onRefresh: refresh,
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Card(
                child: ListTile(
                  title: Text(
                    details.name,
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  subtitle: Text('UID: ${details.uid}'),
                ),
              ),
              const SizedBox(height: 12),
              ...details.properties.entries.map(
                    (e) => Card(
                  child: ListTile(
                    title: Text(
                      e.key.replaceAll('_', ' ').toUpperCase(),
                    ),
                    subtitle: Text('${e.value}'),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    ),
  );
}

class FavoritesPage extends StatefulWidget {
  const FavoritesPage({super.key});

  @override
  State<FavoritesPage> createState() => _FavoritesPageState();
}

class _FavoritesPageState extends State<FavoritesPage> {
  late Future<List<StarItem>> futureFavorites = repository.getFavorites();

  @override
  void initState() {
    super.initState();
    FirebaseAnalytics.instance.logEvent(name: 'favorites_opened');
  }

  void reload() {
    setState(() {
      futureFavorites = repository.getFavorites();
    });
  }

  Future<void> removeFavorite(StarItem item) async {
    await repository.toggleFavorite(item);
    reload();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Ulubione')),
    body: FutureList<StarItem>(
      future: futureFavorites,
      emptyText: 'Brak ulubionych elementów.',
      errorText: 'Nie udało się pobrać ulubionych.',
      onRetry: () async => reload(),
      builder: (items) => ListView.builder(
        padding: const EdgeInsets.all(12),
        itemCount: items.length,
        itemBuilder: (_, i) {
          final item = items[i];

          return Card(
            child: ListTile(
              leading: const Icon(Icons.star),
              title: Text(item.name),
              subtitle: Text(item.category),
              trailing: IconButton(
                icon: const Icon(Icons.delete),
                onPressed: () => removeFavorite(item),
              ),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => DetailsPage(item: item)),
              ),
            ),
          );
        },
      ),
    ),
  );
}

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  bool analyticsEnabled = true;

  @override
  void initState() {
    super.initState();
    FirebaseAnalytics.instance.logEvent(name: 'settings_opened');
  }

  void showMessage(String text) {
    if (!mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text)),
    );
  }

  Future<void> clearCache() async {
    await AppDatabase.instance.clearDetailsCache();
    await FirebaseAnalytics.instance.logEvent(name: 'cache_cleared');
    showMessage('Wyczyszczono cache szczegółów.');
  }

  Future<void> changeAnalytics(bool value) async {
    setState(() => analyticsEnabled = value);

    await FirebaseAnalytics.instance.setAnalyticsCollectionEnabled(value);

    await FirebaseAnalytics.instance.logEvent(
      name: 'analytics_switch_changed',
      parameters: {'enabled': value},
    );
  }

  Future<void> testCrashlytics() async {
    await FirebaseCrashlytics.instance.log('Testowy log z ekranu ustawień');

    await FirebaseCrashlytics.instance.recordError(
      Exception('Testowy błąd Crashlytics'),
      StackTrace.current,
      fatal: false,
    );

    showMessage('Zapisano testowy log Crashlytics.');
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Ustawienia')),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Card(
          child: SwitchListTile(
            title: const Text('Firebase Analytics'),
            subtitle: const Text(
              'Włączanie lub wyłączanie zbierania analityki.',
            ),
            value: analyticsEnabled,
            onChanged: changeAnalytics,
          ),
        ),
        SettingsTile(
          icon: Icons.delete,
          title: 'Wyczyść cache',
          subtitle: 'Usuwa zapisane szczegóły z lokalnej bazy danych.',
          onTap: clearCache,
        ),
        SettingsTile(
          icon: Icons.bug_report,
          title: 'Test Crashlytics',
          subtitle: 'Zapisuje testowy log do Firebase Crashlytics.',
          onTap: testCrashlytics,
        ),
        const SettingsTile(
          icon: Icons.info,
          title: 'O aplikacji',
          subtitle: 'Star Wars Explorer korzysta z REST API, SQLite i Firebase.',
        ),
      ],
    ),
  );
}

class SettingsTile extends StatelessWidget {
  final IconData icon;
  final String title, subtitle;
  final VoidCallback? onTap;

  const SettingsTile({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) => Card(
    child: ListTile(
      leading: Icon(icon),
      title: Text(title),
      subtitle: Text(subtitle),
      onTap: onTap,
    ),
  );
}

class FutureList<T> extends StatelessWidget {
  final Future<List<T>> future;
  final String emptyText, errorText;
  final Future<void> Function() onRetry;
  final Widget Function(List<T>) builder;

  const FutureList({
    super.key,
    required this.future,
    required this.emptyText,
    required this.errorText,
    required this.onRetry,
    required this.builder,
  });

  @override
  Widget build(BuildContext context) => FutureBuilder<List<T>>(
    future: future,
    builder: (_, snapshot) {
      if (snapshot.connectionState == ConnectionState.waiting) {
        return const Center(child: CircularProgressIndicator());
      }

      if (snapshot.hasError) {
        return ErrorView(text: errorText, onRetry: onRetry);
      }

      final items = snapshot.data ?? [];

      return items.isEmpty ? Center(child: Text(emptyText)) : builder(items);
    },
  );
}

class ErrorView extends StatelessWidget {
  final String text;
  final Future<void> Function() onRetry;

  const ErrorView({
    super.key,
    required this.text,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.wifi_off, size: 64),
          const SizedBox(height: 16),
          Text(text, textAlign: TextAlign.center),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh),
            label: const Text('Spróbuj ponownie'),
          ),
        ],
      ),
    ),
  );
}