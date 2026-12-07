CSC = csc.exe

.PHONY: all clean
all: DemoNetwork.dll

DemoNetwork.dll: DemoNetwork.cs Makefile
	$(CSC) -nologo -target:library -optimize+ -warnaserror+ -out:$@ DemoNetwork.cs

clean:
	rm -f DemoNetwork.dll
