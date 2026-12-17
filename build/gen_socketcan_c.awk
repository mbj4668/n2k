BEGIN {
    printf("#include <stdio.h>\n");
    printf("#include <sys/socket.h>\n");
    printf("#include <linux/net_tstamp.h>\n");
    printf("#include <linux/can.h>\n");
    printf("#include <linux/can/raw.h>\n");
    printf("\n");
    printf("int main(void) {\n");
}

/^%%/ {
    printf("  printf(\"%%s\\n\", \"%s\");\n", $0);
    next;
}

/^$/ {
    printf("  printf(\"\\n\");\n");
    next;
}

$2 == "u" {
    printf("  printf(\"-define(%s, %%u).\\n\", %s);\n", $1, $1);
    next;
}

$2 == "X" {
    printf("  printf(\"-define(%s, 16#%%X).\\n\", %s);\n", $1, $1);
    next;
}


END {
    printf("  return 0;\n");
    printf("}\n");
}


