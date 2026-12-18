import 'package:mesh_mapper/services/app_auth/tag_reservations.dart';
import 'package:mesh_mapper/models/api_queue_item.dart';

String token(int n) => "MM:2${n.toString().padLeft(9, '0')}A";
Map<String, dynamic> block(int first) => {
      'first_counter': first,
      'issued_through': (first + 63).clamp(0, 2047),
      'tags': [for (int i = first; i < first + 64 && i <= 2047; i++) token(i)]
    };
ApiQueueItem capture(IssuedTag tag) => ApiQueueItem.fromTx(
    latitude: 0,
    longitude: 0,
    heardRepeats: 'None',
    timestamp: 1,
    externalAntenna: false,
    pingCounter: tag.counter,
    wireTag: tag.bare);
