import sys
print "hello, %s" % sys.argv[0]
try:
    mode = 0755
except IOError, e:
    print e
