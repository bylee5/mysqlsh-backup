// 현재 세션 서버(소스)에 대해 업그레이드 호환성 검사
//   MSB_TARGET_VERSION : 예) 8.4
util.checkForServerUpgrade(null, {
    targetVersion: os.getenv("MSB_TARGET_VERSION") || "8.4",
    outputFormat: "TEXT"
});
