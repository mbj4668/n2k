FILES = $(wildcard *.csv)

# The *.csv files are checked against *.csv.expect by the eunit
# module n2k_csv_files_tests; run 'make eunit' in the top directory.
all:


# needs canbot `analyzer` in PATH
compare:
	@for f in $(FILES); do						\
		echo "=========================================";	\
		echo $$f;						\
		echo "------------";					\
		analyzer -q  < $$f;					\
		echo "----";						\
		../bin/n2k convert -q --infmt csv -f pretty $$f;		\
	done

clean:
	rm -f *.diff *.out

.PHONY: all compare clean
