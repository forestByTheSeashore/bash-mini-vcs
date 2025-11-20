.PHONY: test package clean

TEST_SHELL ?= bash

test:
	$(TEST_SHELL) test.sh

package:
	$(TEST_SHELL) package.sh

clean:
	rm -f submission.zip
