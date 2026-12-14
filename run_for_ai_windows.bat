@echo off
chcp 65001 > nul
echo ===================================================
echo [1 for AI - Windows Edition] 앱을 실행합니다...
echo Google Drive 및 Blue Cloud 양방향 동기화 활성화
echo ===================================================

where flutter >nul 2>nul
if %errorlevel% neq 0 (
    echo [오류] Flutter SDK가 환경 변수 PATH에 설정되어 있지 않습니다.
    echo Flutter SDK 경로를 확인해 주세요.
    pause
    exit /b 1
)

echo [1/2] Flutter 종속성 확인 중...
call flutter pub get

echo [2/2] 1 for AI Windows 데스크톱 앱 빌드 및 실행...
call flutter run -d windows -t lib/for_ai_windows_main.dart

pause
