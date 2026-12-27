/// App-wide constants — same Supabase backend as the web app.
class AppConfig {
  /// Keep in sync with pubspec.yaml `version:` — shown in the avatar menu.
  static const appVersion = '1.3.2';

  static const supabaseUrl = 'https://ncnppcmlxdaabuwkcbtm.supabase.co';
  static const supabaseAnonKey =
      'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6Im5jbnBwY21seGRhYWJ1d2tjYnRtIiwicm9sZSI6ImFub24iLCJpYXQiOjE3NzcxNjg3NTEsImV4cCI6MjA5Mjc0NDc1MX0.bfUzVo4WvMdjAtZl9NdCf8Q7CScghg-oWTRFLlhHaTs';

  static const hatcheries = [
    'Chengkau',
    'Kluang',
    'K.Kangsar',
    'Sg. Sayong',
    'Kota',
    'External',
  ];

  static const customerTypes = ['Customer', 'Contract Farm', 'Company Farm'];

  static const breeds = ['COBB', 'ROSS'];
}
