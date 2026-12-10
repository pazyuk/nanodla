XCB = xcodebuild -project nanoDLA.xcodeproj -scheme nanoDLA -derivedDataPath build -quiet
APP = build/Build/Products/Release/nanoDLA.app

.PHONY: gen build appstore test run install icon clean
gen:
	xcodegen generate --quiet
build: gen
	$(XCB) -configuration Release build
# Сборка в песочнице, какая уходит в App Store Connect, с подписью для
# локального запуска — проверить, что в песочнице всё работает.
appstore: gen
	$(XCB) -configuration AppStore build
test:
	swift test
run: build
	open $(APP)
install: build
	rm -rf /Applications/nanoDLA.app
	cp -R $(APP) /Applications/
# Regenerates the icon set from assets/icon.png (1024x1024).
icon:
	for px in 16 32 64 128 256 512; do \
	  sips -z $$px $$px assets/icon.png --out Resources/Assets.xcassets/AppIcon.appiconset/icon_$$px.png >/dev/null; \
	done
	cp assets/icon.png Resources/Assets.xcassets/AppIcon.appiconset/icon_1024.png
clean:
	rm -rf build dist .build nanoDLA.xcodeproj
