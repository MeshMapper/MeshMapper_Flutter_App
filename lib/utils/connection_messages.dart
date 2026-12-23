/// A failed request does not establish that the phone has no internet.
const connectionInterrupted = 'Connection interrupted';
const serverUnreachable =
    'We couldn’t reach MeshMapper. Check your connection and try again.';
const verificationUnavailable =
    'We couldn’t verify upload access right now. Check your connection and try again.';
const uploadUnconfirmed =
    'We couldn’t confirm your upload with MeshMapper. Check your connection and try again.';
const radioExportFailed =
    'Couldn’t read the radio’s contact. Restart the radio and reconnect.';
const radioRegistrationFailed =
    'Try sending an advert from the MeshCore app. Once an observer hears it, reconnect to MeshMapper.';

const radioRegistrationMessages = {
  'radio_clock':
      'The radio’s clock is off by more than a day. Check its time and reconnect.',
  'invalid_name': 'Check the radio’s name in MeshCore and reconnect.',
  'region_mismatch':
      'The registration region doesn’t match your location. Check your GPS fix and reconnect.',
  'invalid_advert':
      'MeshMapper couldn’t verify the radio’s contact. $radioRegistrationFailed',
};
