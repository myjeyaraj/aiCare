import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// Supplied at build time so no project URL or key lives in the source:
//   flutter run --dart-define-from-file=env.json
// See env.example.json. Only ever use the publishable (anon) key here,
// never the service_role / secret key.
const supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const supabasePublishableKey =
    String.fromEnvironment('SUPABASE_PUBLISHABLE_KEY');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (supabaseUrl.isEmpty || supabasePublishableKey.isEmpty) {
    runApp(const MissingConfigApp());
    return;
  }
  await Supabase.initialize(
    url: supabaseUrl,
    publishableKey: supabasePublishableKey,
  );
  runApp(const CareNotesApp());
}

class MissingConfigApp extends StatelessWidget {
  const MissingConfigApp({super.key});

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(
      home: Scaffold(
        body: Padding(
          padding: EdgeInsets.all(24),
          child: Center(
            child: Text(
              'Supabase is not configured.\n\n'
              'Copy env.example.json to env.json, fill in your project URL '
              'and publishable key, then run:\n\n'
              'flutter run --dart-define-from-file=env.json',
            ),
          ),
        ),
      ),
    );
  }
}

class CareNotesApp extends StatelessWidget {
  const CareNotesApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'AI Care Notes Demo',
      theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
      home: const DemoHomePage(),
    );
  }
}

class DemoHomePage extends StatefulWidget {
  const DemoHomePage({super.key});

  @override
  State<DemoHomePage> createState() => _DemoHomePageState();
}

class _DemoHomePageState extends State<DemoHomePage> {
  final supabase = Supabase.instance.client;
  final recorder = AudioRecorder();

  String? visitId;
  String? audioPath;
  bool isRecording = false;
  bool busy = false;
  String output = 'Sign in, create a demo visit, then record a note.';

  Future<void> signIn() async {
    final emailController = TextEditingController();
    final passwordController = TextEditingController();

    final credentials = await showDialog<Map<String, String>>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Demo staff sign-in'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: emailController,
              decoration: const InputDecoration(labelText: 'Test email'),
            ),
            TextField(
              controller: passwordController,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'Password'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, {
              'email': emailController.text.trim(),
              'password': passwordController.text,
            }),
            child: const Text('Sign in'),
          ),
        ],
      ),
    );

    if (credentials == null) return;
    try {
      await supabase.auth.signInWithPassword(
        email: credentials['email']!,
        password: credentials['password']!,
      );
      setState(() => output = 'Signed in as ${supabase.auth.currentUser!.email}');
    } catch (e) {
      setState(() => output = 'Sign-in failed: $e');
    }
  }

  Future<void> createDemoVisit() async {
    final user = supabase.auth.currentUser;
    if (user == null) {
      setState(() => output = 'Please sign in first.');
      return;
    }

    try {
      final row = await supabase.from('care_visits').insert({
        'user_id': user.id,
        'service_user_label': 'Demo service user Alex',
        'notes': 'Fictional training record',
        'status': 'draft',
      }).select('id').single();

      setState(() {
        // care_visits.id is bigint in the live database (uuid in older
        // migrations), so read it either way.
        visitId = row['id'].toString();
        output = 'Created fictional demo visit: $visitId';
      });
    } catch (e) {
      setState(() => output = 'Could not create visit: $e');
    }
  }

  Future<void> startRecording() async {
    if (visitId == null) {
      setState(() => output = 'Create a demo visit first.');
      return;
    }
    final hasPermission = await recorder.hasPermission();
    if (!hasPermission) {
      setState(() => output = 'Microphone permission was not granted.');
      return;
    }

    final directory = await getTemporaryDirectory();
    audioPath = '${directory.path}/visit-note-${DateTime.now().millisecondsSinceEpoch}.m4a';

    await recorder.start(
      const RecordConfig(encoder: AudioEncoder.aacLc, bitRate: 128000, sampleRate: 44100),
      path: audioPath!,
    );

    setState(() {
      isRecording = true;
      output = 'Recording a fictional demo note...';
    });
  }

  Future<void> stopAndProcess() async {
    if (!isRecording || audioPath == null || visitId == null) return;

    setState(() {
      busy = true;
      output = 'Stopping recording and uploading audio...';
    });

    try {
      final path = await recorder.stop();
      setState(() => isRecording = false);
      if (path == null) throw Exception('No audio file was created.');

      final user = supabase.auth.currentUser;
      if (user == null) throw Exception('Please sign in again.');

      final storagePath = '${user.id}/$visitId.m4a';
      final file = File(path);

      await supabase.storage.from('visit-audio').upload(
        storagePath,
        file,
        fileOptions: const FileOptions(
          contentType: 'audio/mp4',
          upsert: true,
        ),
      );

      setState(() => output = 'Audio uploaded. Transcribing and preparing draft...');

      final result = await supabase.functions.invoke(
        'process-visit-audio',
        body: {
          'visit_id': visitId,
          'storage_path': storagePath,
        },
      );

      if (result.status < 200 || result.status >= 300) {
        throw Exception(result.data);
      }

      final data = result.data as Map<String, dynamic>;
      setState(() {
        output = '''
TRANSCRIPT

${data['transcript']}

AI SUMMARY DRAFT

${data['summary']}

Status: ${data['status']}
Human review required: ${data['requires_human_review']}
''';
      });
    } catch (e) {
      setState(() => output = 'Processing failed: $e');
    } finally {
      setState(() => busy = false);
    }
  }

  @override
  void dispose() {
    recorder.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final user = supabase.auth.currentUser;
    return Scaffold(
      appBar: AppBar(title: const Text('AI Care Notes — Demo')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(user == null ? 'Not signed in' : 'Signed in: ${user.email}'),
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: signIn,
              child: const Text('Sign in with test account'),
            ),
            FilledButton(
              onPressed: busy ? null : createDemoVisit,
              child: const Text('Create demo visit'),
            ),
            const SizedBox(height: 8),
            FilledButton.icon(
              onPressed: busy || isRecording ? null : startRecording,
              icon: const Icon(Icons.mic),
              label: const Text('Start recording'),
            ),
            FilledButton.tonalIcon(
              onPressed: busy || !isRecording ? null : stopAndProcess,
              icon: const Icon(Icons.stop),
              label: const Text('Stop and process'),
            ),
            if (busy) const LinearProgressIndicator(),
            const SizedBox(height: 16),
            const Text('Result', style: TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Expanded(
              child: SingleChildScrollView(
                child: SelectableText(output),
              ),
            ),
            const Text(
              'Fictional demo only. AI output is unapproved until checked by a human.',
              style: TextStyle(fontSize: 12, color: Colors.deepOrange),
            ),
          ],
        ),
      ),
    );
  }
}
