# CCAPlayer 3.92 isolated build driver (inherited build.yml)
.PHONY: clean package
clean:
	@echo clean-ok
package:
	bash CCAPlayer/build_ci.sh
