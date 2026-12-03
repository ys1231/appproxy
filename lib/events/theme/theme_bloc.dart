import 'package:bloc/bloc.dart';
import 'package:flutter/material.dart';
import 'package:meta/meta.dart';

part 'theme_event.dart';
part 'theme_state.dart';

class ThemeBloc extends Bloc<ThemeEvent, ThemeState> {
  /// [initial]：启动时回读的已保存主题（main.dart 传入）
  ThemeBloc([ThemeMode initial = ThemeMode.light]) : super(ThemeState(initial)) {
    on<SetThemeEvent>((event, emit) {
      emit(ThemeState(event.themeMode));
    });
  }
}
