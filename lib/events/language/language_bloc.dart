import 'dart:ui';

import 'package:bloc/bloc.dart';
import 'package:meta/meta.dart';
part 'language_event.dart';
part 'language_state.dart';

class LanguageBloc extends Bloc<LanguageEvent, LanguageState> {
  /// [initial]：启动时回读的已保存语言（main.dart 传入）
  LanguageBloc([Locale initial = const Locale('zh', 'CN')])
      : super(LanguageState(initial)) {
    on<SetLanguageEvent>((event, emit) {
      emit(LanguageState(event.locale));
    });
  }
}
