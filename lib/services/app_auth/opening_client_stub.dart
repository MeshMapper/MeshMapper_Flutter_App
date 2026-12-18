import 'package:http/http.dart' as http;

/// A browser cannot tell whether a failed request opened a connection, so
/// every failure there counts as possibly sent.
http.Client openingClient() => http.Client();
